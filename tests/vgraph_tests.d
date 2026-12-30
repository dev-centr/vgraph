module vgraph_tests;

import core.thread : Thread;
import core.time : dur;
import std.algorithm.searching : canFind;
import std.conv : to;
import std.exception : assertThrown;
import std.file : dirEntries, exists, mkdirRecurse, remove, rmdirRecurse, SpanMode;
import std.path : buildNormalizedPath, buildPath;
import std.process : environment, thisProcessID;
import std.string : replace;
import vgraph.engine;
import vgraph.eventlog;
import vgraph.graph;
import vgraph.journal;
import vgraph.types;
import vgraph.vfs;

private string makeTempDir(string label)
{
    static size_t counter = 0;
    ++counter;
    auto root = buildNormalizedPath(
        environment.get("LOCALAPPDATA", environment.get("TEMP", ".")),
        "vgraph", "test-scratch",
        label ~ "-" ~ thisProcessID.to!string ~ "-" ~ counter.to!string
    );
    if (exists(root))
        rmdirRecurse(root);
    mkdirRecurse(root);
    return root;
}

private string[] listAllRelativeFiles(string dir)
{
    string[] out_;
    foreach (entry; dirEntries(dir, SpanMode.depth))
    {
        auto rel = entry.name[dir.length .. $];
        if (rel.length > 0 && (rel[0] == '/' || rel[0] == '\\'))
            rel = rel[1 .. $];
        out_ ~= rel.replace("\\", "/");
    }
    return out_;
}

unittest
{
    // Pure @nogc classification & validation checks.
    assert(isValidHexSha256(EMPTY_SHA256));
    assert(isValidHexSha256(GENESIS_HASH));
    assert(!isValidHexSha256("UPPERCASE"));
    assert(!isValidHexSha256("abc123"));
    assert(isValidName("feat-1_alpha.v2"));
    assert(!isValidName(".."));
    assert(!isValidName("a/b"));

    DurabilityTier dt;
    assert(parseDurabilityTier("ephemeral_ram", dt) && dt == DurabilityTier.ephemeral_ram);
    assert(parseDurabilityTier("hash_and_chat_journal", dt) && dt == DurabilityTier.hash_and_chat_journal);
    assert(parseDurabilityTier("flushed_snapshot", dt) && dt == DurabilityTier.flushed_snapshot);
    assert(!parseDurabilityTier("unknown", dt));
    assert(tierRank(DurabilityTier.ephemeral_ram) < tierRank(DurabilityTier.hash_and_chat_journal));
    assert(tierRank(DurabilityTier.hash_and_chat_journal) < tierRank(DurabilityTier.flushed_snapshot));

    assert(signoffBlocksFlush(true, false, false, false));
    assert(!signoffBlocksFlush(true, false, true, false));
    assert(signoffBlocksFlush(true, false, true, true));
    assert(!signoffBlocksFlush(true, true, false, true));

    assert(isStaleVersion(2, 0, 3));
    assert(isStaleVersion(3, 3, 3));
    assert(!isStaleVersion(4, 3, 4));

    assertThrown!VgraphException(normalizeRelPath("../escape.d"));
    assertThrown!VgraphException(normalizeRelPath("/abs/path.d"));
    assertThrown!VgraphException(normalizeRelPath("C:/win/abs.d"));
    assertThrown!VgraphException(normalizeRelPath(".git/config"));
    assert(normalizeRelPath("./src//foo\\bar.d") == "src/foo/bar.d");
}

unittest
{
    // 1. Zero target-dir pollution prior to flush + content-addressed dedup.
    auto tmp = makeTempDir("zero-pollution");
    scope (exit) rmdirRecurse(tmp);
    auto repo = buildPath(tmp, "repo");
    auto state = buildPath(tmp, "state");
    mkdirRecurse(buildPath(repo, "src"));
    atomicWriteText(buildPath(repo, "src/existing.d"), "module existing;\nint x = 1;\n", false);

    auto ws = VgraphWorkspace.initWorkspace(repo, state);
    ws.createOverlay("spec", "base", "agent-a");
    auto r1 = ws.edit("spec", "src/new_file.d", cast(const(ubyte)[]) "module nf;\nstruct Item {}\n", "agent-a");
    auto r2 = ws.edit("spec", "src/dup_file.d", cast(const(ubyte)[]) "module nf;\nstruct Item {}\n", "agent-b");
    auto r3 = ws.edit("spec", "src/existing.d", cast(const(ubyte)[]) "module existing;\nint x = 2;\n", "agent-a");
    ws.signoff("spec", "reviewer", SignoffStatus.approved, "looks clean");
    ws.save();

    assert(!r1.dedupHit);
    assert(r2.dedupHit);
    assert(r1.newSha256 == r2.newSha256);
    assert(ws.vfs.blobs.blobCount() == 2); // 3 logical writes, 2 unique blobs
    assert(ws.vfs.blobs.dedupHits() == 1);
    assert(r3.op == OverlayOp.modify);

    // Target repo must still be completely untouched.
    auto filesBefore = listAllRelativeFiles(repo);
    assert(!filesBefore.canFind("src/new_file.d"));
    assert(!filesBefore.canFind("src/dup_file.d"));
    assert(!filesBefore.canFind("vfs-state.json"));
    assert(readTextUtf8(buildPath(repo, "src/existing.d")) == "module existing;\nint x = 1;\n");

    // Verify external state dir stays outside repo root.
    assert(ws.verifyLog().ok);

    // Flush now materializes strictly approved changes.
    auto fr = ws.flush("spec", true, false, false, true);
    assert(fr.writtenFiles == 3);
    assert(fr.deletedFiles == 0);
    assert(fr.fsyncCalls == 3);
    assert(readTextUtf8(buildPath(repo, "src/new_file.d")) == "module nf;\nstruct Item {}\n");
    assert(readTextUtf8(buildPath(repo, "src/existing.d")) == "module existing;\nint x = 2;\n");
    assert(ws.verifyLog().ok);
}

unittest
{
    // 2. Per-version sign-off gating: unsigned blocked, edit invalidates old sign-off,
    // rejection vetoes approval, force overrides explicitly.
    auto tmp = makeTempDir("signoff-gate");
    scope (exit) rmdirRecurse(tmp);
    auto repo = buildPath(tmp, "repo");
    auto state = buildPath(tmp, "state");
    mkdirRecurse(repo);

    auto ws = VgraphWorkspace.initWorkspace(repo, state);
    ws.createOverlay("gate", "base", "agent-a");
    ws.edit("gate", "a.txt", cast(const(ubyte)[]) "v1\n", "agent-a");

    // Unsigned flush refused.
    assertThrown!VgraphException(ws.flush("gate", true, false));
    assert(!exists(buildPath(repo, "a.txt")));

    // Sign off on v1, then edit -> advances to v2, invalidating v1 approval.
    ws.signoff("gate", "agent-b", SignoffStatus.approved, "ok v1");
    ws.edit("gate", "a.txt", cast(const(ubyte)[]) "v2\n", "agent-a");
    assertThrown!VgraphException(ws.flush("gate", true, false));
    assert(!exists(buildPath(repo, "a.txt")));

    // Approval + explicit rejection on same version -> rejection vetoes.
    ws.signoff("gate", "agent-b", SignoffStatus.approved, "ok v2");
    ws.signoff("gate", "agent-c", SignoffStatus.rejected, "needs fix");
    assertThrown!VgraphException(ws.flush("gate", true, false));

    // Explicit force overrides gating and records schema.forced = true.
    auto res = ws.flush("gate", true, true, false, true);
    assert(res.schema.forced);
    assert(readTextUtf8(buildPath(repo, "a.txt")) == "v2\n");
}

unittest
{
    // 3. Version-gated async background writer rejects stale writes (tgc.Region safe).
    auto tmp = makeTempDir("async-stale");
    scope (exit) rmdirRecurse(tmp);
    auto repo = buildPath(tmp, "repo");
    auto state = buildPath(tmp, "state");
    mkdirRecurse(repo);

    auto ws = VgraphWorkspace.initWorkspace(repo, state);
    ws.createOverlay("race", "base", "agent-a");
    auto e1 = ws.edit("race", "data.txt", cast(const(ubyte)[]) "old-v1\n", "agent-a");
    auto target = buildPath(repo, "data.txt");

    auto writer = ws.asyncWriter();
    scope (exit) writer.stop();

    // Enqueue delayed v1 write while v1 is still current.
    const accepted1 = writer.enqueue("race", "data.txt", target, e1.newSha256,
        cast(const(ubyte)[]) "old-v1\n", false, e1.snapshotVersion, true, 120);
    assert(accepted1);

    // Advance RAM immediately to v2 before delayed v1 finishes!
    auto e2 = ws.edit("race", "data.txt", cast(const(ubyte)[]) "new-v2\n", "agent-b");
    writer.waitIdle();

    // Worker must have seen live v2 > queued v1 and rejected v1 as stale!
    auto st1 = writer.stats();
    assert(st1.staleRejected == 1);
    assert(st1.written == 0);
    assert(!exists(target));

    // Enqueue v2 -> accepted and written.
    const accepted2 = writer.enqueue("race", "data.txt", target, e2.newSha256,
        cast(const(ubyte)[]) "new-v2\n", false, e2.snapshotVersion, true, 0);
    assert(accepted2);
    writer.waitIdle();
    assert(readTextUtf8(target) == "new-v2\n");

    // Attempting to enqueue an even older snapshot after v2 flushed must reject immediately.
    const acceptedOld = writer.enqueue("race", "data.txt", target, e1.newSha256,
        cast(const(ubyte)[]) "old-v1\n", false, e1.snapshotVersion, true, 0);
    assert(!acceptedOld);
    assert(writer.stats().staleRejected == 2);
    assert(readTextUtf8(target) == "new-v2\n");
}

unittest
{
    // 4. Vgraph CoW isolation, cross-repo links, blob-in-graph guard, merge, and drift detection.
    auto tmp = makeTempDir("vgraph-cow");
    scope (exit) rmdirRecurse(tmp);
    auto repo = buildPath(tmp, "repo");
    auto state = buildPath(tmp, "state");
    mkdirRecurse(repo);

    auto ws = VgraphWorkspace.initWorkspace(repo, state);
    ws.createOverlay("refactor", "base", "agent-1");
    ws.edit("refactor", "src/alpha.d",
        cast(const(ubyte)[]) "module alpha;\nimport std.stdio;\nstruct Alpha {}\nclass Runner {}\n",
        "agent-1");
    ws.graph.addCrossRepoLink("refactor", "file:src/alpha.d", "dev-centr/repo-drive", 1);

    // Base graph must remain completely unaffected by speculative overlay edits.
    GraphNode baseLookup;
    assert(!ws.graph.resolveNode("base", "file:src/alpha.d", baseLookup));
    GraphNode ovLookup;
    assert(ws.graph.resolveNode("refactor", "file:src/alpha.d", ovLookup));
    assert(ws.graph.resolveNode("refactor", "sym:src/alpha.d::Alpha", baseLookup));
    assert(ws.graph.resolveNode("refactor", "repo:dev-centr/repo-drive", baseLookup));

    // Reject oversized metadata blobs inside graph nodes.
    GraphNode bloated;
    bloated.id = "file:huge.bin";
    bloated.kind = NodeKind.file;
    bloated.attrs["raw"] = new char[](MAX_GRAPH_ATTR_BYTES + 1).idup;
    assertThrown!VgraphException(ws.graph.upsertNode("refactor", bloated));

    // Clean alignment before merge.
    assert(ws.graph.checkAlignment("refactor", ws.vfs.overlays["refactor"].entries).length == 0);

    // Simulate silent Vgraph digest drift and verify detection.
    GraphNode drifted = ovLookup.clone();
    drifted.contentSha256 = EMPTY_SHA256;
    ws.graph.upsertNode("refactor", drifted);
    auto driftIssues = ws.graph.checkAlignment("refactor", ws.vfs.overlays["refactor"].entries);
    assert(driftIssues.length >= 1);
    bool sawDigestMismatch = false;
    foreach (ref di; driftIssues)
        if (di.kind == "digest_mismatch")
            sawDigestMismatch = true;
    assert(sawDigestMismatch);
    assert(!ws.verifyLog("refactor").ok);

    // Restore alignment, merge into base, verify base receives node + alignment holds.
    ws.graph.upsertNode("refactor", ovLookup);
    assert(ws.verifyLog("refactor").ok);
    const merged = ws.mergeOverlay("refactor", "base", "agent-1");
    assert(merged == 1);
    assert(ws.graph.resolveNode("base", "file:src/alpha.d", baseLookup));
    assert(ws.verifyLog("base").ok);
    // Still zero files written to target repo!
    assert(!exists(buildPath(repo, "src/alpha.d")));
}

unittest
{
    // 5. Append-only hash-chained event log tamper, bit-rot, missing link & out-of-order detection.
    auto tmp = makeTempDir("eventlog-tamper");
    scope (exit) rmdirRecurse(tmp);
    auto repo = buildPath(tmp, "repo");
    auto state = buildPath(tmp, "state");
    mkdirRecurse(repo);

    auto ws = VgraphWorkspace.initWorkspace(repo, state);
    ws.createOverlay("audit", "base", "agent-1");
    ws.edit("audit", "f1.txt", cast(const(ubyte)[]) "one\n", "agent-1");
    ws.edit("audit", "f2.txt", cast(const(ubyte)[]) "two\n", "agent-1");
    ws.edit("audit", "f3.txt", cast(const(ubyte)[]) "three\n", "agent-1");
    ws.save();

    assert(ws.verifyLog().ok);

    // (a) Tamper/bit-rot on content_sha256 without recomputing entry_hash.
    {
        auto logCopy = EventLog.load(ws.eventLog.logPath);
        logCopy.entries[2].contentSha256 = EMPTY_SHA256;
        auto vr = logCopy.verify();
        assert(!vr.ok);
        bool sawTamper = false;
        foreach (er; vr.errors)
            if (er.canFind("Tamper/bit-rot"))
                sawTamper = true;
        assert(sawTamper);
    }

    // (b) Delete middle link (missing link + seq discontinuity).
    {
        auto logCopy = EventLog.load(ws.eventLog.logPath);
        auto broken = logCopy.entries[0 .. 2] ~ logCopy.entries[3 .. $];
        logCopy.entries = broken;
        auto vr = logCopy.verify();
        assert(!vr.ok);
        bool sawSeq = false, sawChain = false;
        foreach (er; vr.errors)
        {
            if (er.canFind("Seq discontinuity")) sawSeq = true;
            if (er.canFind("Broken hash chain")) sawChain = true;
        }
        assert(sawSeq && sawChain);
    }

    // (c) Re-chained out-of-order snapshot_version regression.
    {
        auto logCopy = EventLog.load(ws.eventLog.logPath);
        auto bad = EventEntry.init;
        bad.seq = logCopy.entries.length + 1;
        bad.eventId = "evt-regress";
        bad.timestamp = utcTimestamp();
        bad.overlay = "audit";
        bad.snapshotVersion = 1; // older than v3!
        bad.agentId = "agent-1";
        bad.op = "modify";
        bad.path = "f1.txt";
        bad.contentSha256 = EMPTY_SHA256;
        bad.tier = DurabilityTier.hash_and_chat_journal;
        bad.prevHash = logCopy.headHash();
        bad.entryHash = computeEntryHash(bad);
        logCopy.entries ~= bad;
        auto vr = logCopy.verify();
        assert(!vr.ok);
        bool sawOutOfOrder = false;
        foreach (er; vr.errors)
            if (er.canFind("Out-of-order snapshot_version"))
                sawOutOfOrder = true;
        assert(sawOutOfOrder);
    }

    // (d) Corrupted JSON line on disk.
    auto badPath = buildPath(tmp, "corrupt.jsonl");
    atomicWriteText(badPath, "{not valid json\n", false);
    auto corruptLog = EventLog.load(badPath);
    assert(!corruptLog.verify().ok);
}

unittest
{
    // 6. Reconstructive chat-delta journal: exact replay (even after wiping blob store)
    // including CRLF, missing trailing newline, multi-step edit, delete, plus gap reporting.
    auto tmp = makeTempDir("journal-recon");
    scope (exit) rmdirRecurse(tmp);
    auto repo = buildPath(tmp, "repo");
    auto state = buildPath(tmp, "state");
    auto outExact = buildPath(tmp, "out-exact");
    auto outGaps = buildPath(tmp, "out-gaps");
    mkdirRecurse(repo);

    atomicWriteText(buildPath(repo, "crlf.txt"), "line1\r\nline2\r\nline3\r\n", false);
    atomicWriteText(buildPath(repo, "nonl.txt"), "hello\nworld", false);
    atomicWriteText(buildPath(repo, "gone.txt"), "bye\n", false);

    auto ws = VgraphWorkspace.initWorkspace(repo, state);
    ws.createOverlay("chat", "base", "agent-a");
    ws.edit("chat", "crlf.txt", cast(const(ubyte)[]) "line1\r\nlineTWO\r\nline3\r\n", "agent-a", "", "turn:1#crlf");
    ws.edit("chat", "nonl.txt", cast(const(ubyte)[]) "hello\nD-world", "agent-a", "", "turn:2#nonl");
    ws.edit("chat", "nonl.txt", cast(const(ubyte)[]) "hello\nD-world\nmore", "agent-b", "", "turn:3#nonl");
    ws.edit("chat", "created.d", cast(const(ubyte)[]) "module created;\nint v = 42;\n", "agent-b", "", "turn:4#new");
    ws.removePath("chat", "gone.txt", "agent-b", "", "turn:5#del");
    ws.save();

    // Simulate total loss of RAM + persisted blob cache!
    ws.vfs.blobs.clear();
    if (exists(ws.vfs.blobsDir()))
        rmdirRecurse(ws.vfs.blobsDir());

    auto res = ws.reconstruct("chat", outExact);
    assert(res.exactAll);
    assert(res.exactMatches == 4);
    assert(res.divergedCount == 0);
    assert(res.unrecoverableCount == 0);
    assert(readTextUtf8(buildPath(outExact, "crlf.txt")) == "line1\r\nlineTWO\r\nline3\r\n");
    assert(readTextUtf8(buildPath(outExact, "nonl.txt")) == "hello\nD-world\nmore");
    assert(readTextUtf8(buildPath(outExact, "created.d")) == "module created;\nint v = 42;\n");
    assert(!exists(buildPath(outExact, "gone.txt")));

    // Now test honest gap reporting: add an omitted patch + a diverged patch!
    auto ws2 = VgraphWorkspace.open(state, repo);
    auto evOmit = ws2.eventLog.append("chat", 99, "agent-z", "create", "lost.txt",
        sha256HexStr("never persisted\n"), DurabilityTier.ephemeral_ram, true);
    ws2.journal.append(evOmit.eventId, "chat", 99, "agent-z", "lost.txt", "create",
        "", sha256HexStr("never persisted\n"), "", "omitted", "unpersisted scratch", "turn:6#lost", true);

    auto evDiv = ws2.eventLog.append("chat", 100, "agent-z", "create", "drift.txt",
        sha256HexStr("expected-content\n"), DurabilityTier.hash_and_chat_journal, true);
    ws2.journal.append(evDiv.eventId, "chat", 100, "agent-z", "drift.txt", "create",
        "", sha256HexStr("actual-content\n"),
        generateUnifiedPatch("", "actual-content\n", "drift.txt"),
        "complete", "approx recreation", "turn:7#drift", true);

    auto gapRes = ws2.reconstruct("chat", outGaps);
    assert(!gapRes.exactAll);
    assert(gapRes.unrecoverableCount == 1);
    assert(gapRes.divergedCount == 1);
    assert(gapRes.exactMatches == 4);
}

unittest
{
    // 7. Benchmark sanity: 50 edits in RAM + single conversion flush vs 50 direct disk writes.
    auto tmp = makeTempDir("bench");
    scope (exit) rmdirRecurse(tmp);
    auto br = runBenchmark(50, tmp);
    assert(br.edits == 50);
    assert(br.ramFlushCount == 1);
    assert(br.ramFilesWritten == 5);
    assert(br.ramFsyncCount == 5);
    assert(br.diskWriteCount == 50);
    assert(br.diskFsyncCount == 50);
    assert(br.dedupHits >= 4);
    assert(br.overlayIntegrityOk);
    assert(br.logVerifyOk);
    assert(br.alignmentOk);
    assert(br.finalHashesMatch);
}
