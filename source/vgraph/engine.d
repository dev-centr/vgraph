module vgraph.engine;

import std.algorithm.sorting : sort;
import std.conv : to;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.exception : enforce;
import std.file : exists, mkdirRecurse, rmdirRecurse;
import std.json : JSONValue;
import std.path : buildNormalizedPath, buildPath;
import std.process : environment, thisProcessID;
import std.string : format, splitLines;
import vgraph.eventlog;
import vgraph.graph;
import vgraph.journal;
import vgraph.types;
import vgraph.vfs;

/// Unified coordinator pairing the RAM-cached VFS, separate CoW Vgraph overlay
/// engine, append-only hash-chained event log, and reconstructive chat journal.
final class VgraphWorkspace
{
    RamVfs vfs;
    VgraphEngine graph;
    EventLog eventLog;
    JournalStore journal;
    private VersionGatedAsyncWriter _asyncWriter;

    this(string repoRoot, string stateDir = "", bool enableFileLogs = true)
    {
        this.vfs = new RamVfs(repoRoot, stateDir);
        this.graph = new VgraphEngine(this.vfs.stateDir);
        this.eventLog = new EventLog(enableFileLogs ? buildPath(this.vfs.stateDir, "event-log.jsonl") : "");
        this.journal = new JournalStore(enableFileLogs ? buildPath(this.vfs.stateDir, "chat-journal.jsonl") : "");
    }

    private this(RamVfs vfs, VgraphEngine graph, EventLog eventLog, JournalStore journal)
    {
        this.vfs = vfs;
        this.graph = graph;
        this.eventLog = eventLog;
        this.journal = journal;
    }

    // Note: Do not join background threads inside a GC class destructor (`~this`).
    // Call `stopAsyncWriter()` deterministically when async mode was used.

    string stateDir() const { return vfs.stateDir; }
    string repoRoot() const { return vfs.repoRoot; }

    /// Initialize external state directory for `repoRoot` with zero writes inside `repoRoot`.
    static VgraphWorkspace initWorkspace(string repoRoot, string stateDir = "")
    {
        auto normRepo = normalizeAbsDir(repoRoot);
        enforce!VgraphException(exists(normRepo), "Target repository directory does not exist: " ~ normRepo);
        auto ws = new VgraphWorkspace(normRepo, stateDir, true);
        if (!exists(ws.stateDir()))
            mkdirRecurse(ws.stateDir());
        if (ws.eventLog.entries.length == 0 && !exists(ws.eventLog.logPath))
        {
            ws.eventLog.append("base", 0, "system", "init", "", "",
                DurabilityTier.hash_and_chat_journal, true);
        }
        ws.save();
        return ws;
    }

    /// Open an existing workspace from `stateDir` (or default external dir for `repoRoot`).
    static VgraphWorkspace open(string stateDir = "", string repoRoot = "")
    {
        string resolvedState = stateDir;
        if (resolvedState.length == 0)
        {
            auto target = repoRoot.length > 0 ? repoRoot : ".";
            resolvedState = defaultStateDir(target);
        }
        auto vfs = RamVfs.loadState(resolvedState, repoRoot);
        auto graph = VgraphEngine.loadState(vfs.stateDir);
        auto logPath = buildPath(vfs.stateDir, "event-log.jsonl");
        auto jnlPath = buildPath(vfs.stateDir, "chat-journal.jsonl");
        auto eventLog = EventLog.load(logPath);
        auto journal = JournalStore.load(jnlPath);
        return new VgraphWorkspace(vfs, graph, eventLog, journal);
    }

    /// Persist metadata, blobs, and graph state to external `stateDir`.
    void save() const
    {
        vfs.saveState();
        graph.saveState();
    }

    /// Obtain (or lazily start) the version-gated async writer linked to this VFS.
    VersionGatedAsyncWriter asyncWriter()
    {
        if (_asyncWriter is null)
            _asyncWriter = new VersionGatedAsyncWriter(&vfs.currentPathVersion);
        return _asyncWriter;
    }

    void stopAsyncWriter()
    {
        if (_asyncWriter !is null)
            _asyncWriter.stop();
    }

    /// Create an isolated overlay in both VFS and Vgraph (zero target repo pollution).
    OverlayState createOverlay(string name, string parentName = "base",
                               string agentId = "agent", bool persistLog = true)
    {
        auto ov = vfs.createOverlay(name, parentName);
        graph.createOverlay(name, parentName);
        eventLog.append(name, ov.currentVersion, agentId, "overlay_create", "", "",
            persistLog ? DurabilityTier.hash_and_chat_journal : DurabilityTier.ephemeral_ram,
            persistLog);
        return ov;
    }

    /// Apply a RAM edit across VFS, Vgraph, hash-chained event log, and chat journal.
    EditResult edit(string overlayName, string relPath, const(ubyte)[] content,
                    string agentId = "agent", string toolSummary = "", string proseRef = "",
                    bool persistLogs = true, bool recordJournal = true,
                    bool includeBinaryPatch = true)
    {
        auto res = vfs.editContent(overlayName, relPath, content, agentId);
        auto sem = res.newIsText ? extractSemantics(res.relPath, res.newText) : ExtractedSemantics.init;
        graph.recordFileEdit(overlayName, res.relPath, res.newSha256,
            res.snapshotVersion, agentId, res.op, sem);

        auto tier = persistLogs && recordJournal
            ? DurabilityTier.hash_and_chat_journal
            : DurabilityTier.ephemeral_ram;
        auto ev = eventLog.append(overlayName, res.snapshotVersion, agentId,
            overlayOpName(res.op), res.relPath, res.newSha256, tier, persistLogs);

        if (recordJournal)
        {
            string patch, patchStatus;
            if (res.newIsText && (!res.prevExists || res.prevIsText))
            {
                patch = generateUnifiedPatch(res.prevText, res.newText, res.relPath);
                patchStatus = "complete";
            }
            else if (includeBinaryPatch)
            {
                patch = encodeBinaryPatch(content);
                patchStatus = "binary_base64";
            }
            else
            {
                patch = "";
                patchStatus = "binary_omitted";
            }

            auto summary = toolSummary.length > 0
                ? toolSummary
                : makeAutoSummary(overlayOpName(res.op), res.relPath, res.prevText, res.newText, res.newIsText);
            journal.append(ev.eventId, overlayName, res.snapshotVersion, agentId,
                res.relPath, overlayOpName(res.op), res.prevSha256, res.newSha256,
                patch, patchStatus, summary, proseRef, persistLogs);
        }
        return res;
    }

    /// Delete a path inside an overlay (tombstone only until flushed).
    EditResult removePath(string overlayName, string relPath, string agentId = "agent",
                          string toolSummary = "", string proseRef = "",
                          bool persistLogs = true, bool recordJournal = true)
    {
        auto res = vfs.deletePath(overlayName, relPath, agentId);
        ExtractedSemantics emptySem;
        graph.recordFileEdit(overlayName, res.relPath, "",
            res.snapshotVersion, agentId, OverlayOp.delete_, emptySem);

        auto tier = persistLogs && recordJournal
            ? DurabilityTier.hash_and_chat_journal
            : DurabilityTier.ephemeral_ram;
        auto ev = eventLog.append(overlayName, res.snapshotVersion, agentId,
            "delete", res.relPath, "", tier, persistLogs);

        if (recordJournal)
        {
            string patch = res.prevIsText ? generateUnifiedPatch(res.prevText, "", res.relPath) : "";
            string pStatus = res.prevIsText ? "complete" : "binary_omitted";
            auto summary = toolSummary.length > 0 ? toolSummary : ("delete " ~ res.relPath);
            journal.append(ev.eventId, overlayName, res.snapshotVersion, agentId,
                res.relPath, "delete", res.prevSha256, "",
                patch, pStatus, summary, proseRef, persistLogs);
        }
        return res;
    }

    /// Record an explicit per-version sign-off in VFS, Vgraph, and event log.
    SignoffRecord signoff(string overlayName, string agentId, SignoffStatus status,
                          string note = "", bool persistLogs = true)
    {
        auto rec = vfs.signoff(overlayName, agentId, status, note);
        graph.recordSignoff(overlayName, agentId, rec.snapshotVersion, status, note);
        eventLog.append(overlayName, rec.snapshotVersion, agentId, "signoff", "", "",
            persistLogs ? DurabilityTier.hash_and_chat_journal : DurabilityTier.ephemeral_ram,
            persistLogs);
        return rec;
    }

    /// Flush signed-off (or explicitly forced) changes to target repoRoot atomically.
    FlushResult flush(string overlayName, bool requireSignoff = true, bool force = false,
                      bool useAsync = false, bool doFsync = true, bool persistLogs = true)
    {
        auto writer = useAsync ? asyncWriter() : null;
        auto res = vfs.flushToDisk(overlayName, requireSignoff, force, doFsync, writer);
        auto opLabel = useAsync ? "flush_async" : "flush";
        auto agent = res.schema.approvedBy.length > 0 ? res.schema.approvedBy[0] : (force ? "forced" : "system");
        eventLog.append(overlayName, res.schema.snapshotVersion, agent, opLabel, "", "",
            DurabilityTier.flushed_snapshot, persistLogs);
        return res;
    }

    /// Merge an overlay into target overlay (default `"base"`) inside RAM/state only.
    size_t mergeOverlay(string overlayName, string targetOverlay = "base",
                        string agentId = "agent", bool persistLogs = true)
    {
        auto src = vfs.requireOverlay(overlayName);
        auto dirty = src.sortedEntries(true);
        auto merged = vfs.mergeOverlay(overlayName, targetOverlay);
        graph.mergeOverlay(overlayName, targetOverlay);
        auto dst = vfs.requireOverlay(targetOverlay);

        // Keep Vgraph node versions synchronized with the merged VFS entries.
        foreach (ref e; dirty)
        {
            auto nodeId = "file:" ~ e.relPath;
            GraphNode node;
            if (!e.deleted && graph.resolveNode(targetOverlay, nodeId, node))
            {
                node.snapshotVersion = dst.currentVersion;
                node.contentSha256 = e.contentSha256;
                graph.upsertNode(targetOverlay, node);
            }
            string mergeOp = e.deleted ? "merge_delete" : (e.op == OverlayOp.create ? "merge_create" : "merge_modify");
            eventLog.append(targetOverlay, dst.currentVersion, agentId, mergeOp,
                e.relPath, e.deleted ? "" : e.contentSha256,
                persistLogs ? DurabilityTier.hash_and_chat_journal : DurabilityTier.ephemeral_ram,
                persistLogs);
        }

        eventLog.append(targetOverlay, dst.currentVersion, agentId, "overlay_merge", "", "",
            persistLogs ? DurabilityTier.hash_and_chat_journal : DurabilityTier.ephemeral_ram,
            persistLogs);
        return merged;
    }

    /// Drop an overlay from VFS and Vgraph without modifying target repoRoot.
    void dropOverlay(string overlayName, string agentId = "agent", bool persistLogs = true)
    {
        auto ov = vfs.requireOverlay(overlayName);
        const ver = ov.currentVersion;
        vfs.dropOverlay(overlayName);
        graph.dropOverlay(overlayName);
        eventLog.append(overlayName, ver, agentId, "overlay_drop", "", "",
            persistLogs ? DurabilityTier.hash_and_chat_journal : DurabilityTier.ephemeral_ram,
            persistLogs);
    }

    /// Verify hash-chained event log integrity plus VFS<->Vgraph<->EventLog alignment.
    LogVerifyResult verifyLog(string overlayFilter = "") const
    {
        return eventLog.verify(vfs.overlays, graph, overlayFilter);
    }

    /// Reconstruct an overlay strictly from `repoRoot` + `journal`, checking against `eventLog`.
    ReconstructResult reconstruct(string overlayName, string outDir) const
    {
        return reconstructFromJournal(overlayName, vfs.repoRoot, journal, eventLog, outDir);
    }

    private static string makeAutoSummary(string op, string relPath, string beforeText,
                                          string afterText, bool isText)
    {
        if (!isText)
            return op ~ " " ~ relPath ~ " (binary)";
        const bLines = beforeText.length == 0 ? 0 : beforeText.splitLines().length;
        const aLines = afterText.length == 0 ? 0 : afterText.splitLines().length;
        return op ~ " " ~ relPath ~ " (" ~ bLines.to!string ~ "->" ~ aLines.to!string ~ " lines)";
    }
}

/// Metrics returned by `vgraph bench`.
struct BenchResult
{
    size_t edits;
    size_t filesTouched;
    double ramEditsMs;
    double ramFlushMs;
    double ramBatchTotalMs;
    size_t ramFsyncCount;
    size_t ramFlushCount;
    size_t ramFilesWritten;
    double diskDirectTotalMs;
    size_t diskFsyncCount;
    size_t diskWriteCount;
    double speedupFactor;
    size_t uniqueBlobs;
    size_t dedupHits;
    bool overlayIntegrityOk;
    bool logVerifyOk;
    bool alignmentOk;
    bool finalHashesMatch;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["edits"] = edits;
        j["files_touched"] = filesTouched;
        j["ram_edits_ms"] = ramEditsMs;
        j["ram_flush_ms"] = ramFlushMs;
        j["ram_batch_total_ms"] = ramBatchTotalMs;
        j["ram_fsync_count"] = ramFsyncCount;
        j["ram_flush_count"] = ramFlushCount;
        j["ram_files_written"] = ramFilesWritten;
        j["disk_direct_total_ms"] = diskDirectTotalMs;
        j["disk_fsync_count"] = diskFsyncCount;
        j["disk_write_count"] = diskWriteCount;
        j["speedup_factor"] = speedupFactor;
        j["unique_blobs"] = uniqueBlobs;
        j["dedup_hits"] = dedupHits;
        j["overlay_integrity_ok"] = overlayIntegrityOk;
        j["log_verify_ok"] = logVerifyOk;
        j["alignment_ok"] = alignmentOk;
        j["final_hashes_match"] = finalHashesMatch;
        return j;
    }
}

/// Compare an N-edit in-RAM VFS + Vgraph batch followed by a single atomic conversion
/// flush against N individual direct real-disk writes (temp + fsync + rename).
/// Runs strictly inside isolated scratch directories outside any target repo and cleans up.
BenchResult runBenchmark(size_t edits = 50, string scratchParent = "")
{
    enforce!VgraphException(edits >= 1, "Benchmark edit count must be >= 1.");
    const size_t fileCount = 5;

    string baseScratch = scratchParent.length > 0
        ? normalizeAbsDir(scratchParent)
        : buildNormalizedPath(environment.get("LOCALAPPDATA", environment.get("TEMP", ".")),
                              "vgraph", "bench-scratch");
    auto runDir = buildPath(baseScratch, "run-" ~ thisProcessID.to!string ~ "-" ~ sha256HexStr(utcTimestamp())[0 .. 8]);
    auto ramRepo = buildPath(runDir, "ram-target");
    auto ramState = buildPath(runDir, "ram-state");
    auto diskRepo = buildPath(runDir, "disk-target");

    mkdirRecurse(ramRepo);
    mkdirRecurse(ramState);
    mkdirRecurse(diskRepo);
    scope (exit) rmdirQuietly(runDir);

    // Prepare deterministic payloads (reusing some payloads across steps to exercise dedup too).
    string[] relPaths;
    foreach (f; 0 .. fileCount)
        relPaths ~= "src/mod_" ~ f.to!string ~ ".d";

    string[] payloads;
    payloads.reserve(edits);
    foreach (i; 0 .. edits)
    {
        const fIdx = i % fileCount;
        // Every 10th edit repeats rev 0 for mod_0.d to exercise content-addressed dedup.
        const rev = (i >= 10 && i % 10 == 0) ? 0 : i;
        payloads ~= "module demo.mod_" ~ fIdx.to!string ~ ";\n"
            ~ "import std.stdio;\n"
            ~ "struct State_" ~ fIdx.to!string ~ " { int rev = " ~ rev.to!string ~ "; }\n"
            ~ "int compute_" ~ fIdx.to!string ~ "(int x) { return x + " ~ rev.to!string ~ "; }\n";
    }

    // 1. In-RAM VFS + Vgraph batch + single conversion flush.
    auto ws = new VgraphWorkspace(ramRepo, ramState, false);
    ws.createOverlay("bench", "base", "bench-agent", false);

    StopWatch swRamEdits = StopWatch(AutoStart.yes);
    foreach (i; 0 .. edits)
    {
        auto rel = relPaths[i % fileCount];
        ws.edit("bench", rel, cast(const(ubyte)[]) payloads[i],
            "bench-agent", "", "bench:" ~ i.to!string,
            false, false); // keep hot edit loop purely in RAM
    }
    swRamEdits.stop();
    const ramEditsMs = swRamEdits.peek.total!"nsecs" / 1_000_000.0;

    // Sign off and perform a single conversion flush to disk.
    StopWatch swRamFlush = StopWatch(AutoStart.yes);
    ws.signoff("bench", "bench-agent", SignoffStatus.approved, "bench complete", false);
    auto flushRes = ws.flush("bench", true, false, false, true, false);
    swRamFlush.stop();
    const ramFlushMs = swRamFlush.peek.total!"nsecs" / 1_000_000.0;

    auto verifyRes = ws.verifyLog("bench");

    // 2. Direct real-disk writes: one atomic temp + fsync + rename per edit.
    size_t diskWrites = 0;
    size_t diskFsyncs = 0;
    StopWatch swDisk = StopWatch(AutoStart.yes);
    foreach (i; 0 .. edits)
    {
        auto rel = relPaths[i % fileCount];
        auto target = buildPath(diskRepo, rel);
        atomicWriteText(target, payloads[i], true);
        ++diskWrites;
        ++diskFsyncs;
    }
    swDisk.stop();
    const diskTotalMs = swDisk.peek.total!"nsecs" / 1_000_000.0;

    // 3. Verify final on-disk SHA-256 digests match across both approaches.
    bool finalMatch = true;
    size_t filesTouched = 0;
    foreach (f; 0 .. fileCount)
    {
        auto rel = relPaths[f];
        auto pRam = buildPath(ramRepo, rel);
        auto pDisk = buildPath(diskRepo, rel);
        if (!exists(pRam) || !exists(pDisk))
        {
            if (exists(pRam) != exists(pDisk))
                finalMatch = false;
            continue;
        }
        ++filesTouched;
        if (sha256Hex(readAllBytes(pRam)) != sha256Hex(readAllBytes(pDisk)))
            finalMatch = false;
    }

    BenchResult br;
    br.edits = edits;
    br.filesTouched = filesTouched;
    br.ramEditsMs = ramEditsMs;
    br.ramFlushMs = ramFlushMs;
    br.ramBatchTotalMs = ramEditsMs + ramFlushMs;
    br.ramFsyncCount = flushRes.fsyncCalls;
    br.ramFlushCount = ws.vfs.flushCount;
    br.ramFilesWritten = flushRes.writtenFiles;
    br.diskDirectTotalMs = diskTotalMs;
    br.diskFsyncCount = diskFsyncs;
    br.diskWriteCount = diskWrites;
    br.speedupFactor = br.ramBatchTotalMs > 0.0 ? (br.diskDirectTotalMs / br.ramBatchTotalMs) : 0.0;
    br.uniqueBlobs = ws.vfs.blobs.blobCount();
    br.dedupHits = ws.vfs.blobs.dedupHits();
    br.logVerifyOk = verifyRes.errors.length == 0;
    br.alignmentOk = verifyRes.alignmentIssues.length == 0;
    br.finalHashesMatch = finalMatch;
    br.overlayIntegrityOk = verifyRes.ok && finalMatch;
    return br;
}
