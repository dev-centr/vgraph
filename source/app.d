module app;

import std.algorithm.sorting : sort;
import std.conv : to;
import std.exception : enforce;
import std.file : exists;
import std.format : format;
import std.json : JSONValue;
import std.stdio : stderr, stdout, writeln;
import std.string : startsWith, strip;
import tgc.gcobj;
import vgraph.engine;
import vgraph.eventlog;
import vgraph.graph;
import vgraph.journal;
import vgraph.types;
import vgraph.vfs;

private enum string VGRAPH_VERSION = import("VERSION").strip();

private void printUsage()
{
    writeln(
"vgraph " ~ VGRAPH_VERSION ~ " - In-RAM worktree VFS, speculative Vgraph overlays & hash-chained journal\n" ~
"\n" ~
"Usage:\n" ~
"  vgraph init <repo_root> [--state-dir DIR] [--json]\n" ~
"  vgraph overlay create|list|diff|drop|merge <name> [--into TARGET] [--repo DIR] [--state-dir DIR] [--agent ID] [--json]\n" ~
"  vgraph edit <overlay> <rel_path> (--from-file F | --content S | --delete) [--agent ID] [--tool-summary S] [--prose-ref S] [--repo DIR] [--state-dir DIR] [--json]\n" ~
"  vgraph signoff <overlay> --agent ID [--status approved|rejected] [--note S] [--repo DIR] [--state-dir DIR] [--json]\n" ~
"  vgraph flush <overlay> --to-disk [--require-signoff] [--force] [--async] [--no-fsync] [--repo DIR] [--state-dir DIR] [--json]\n" ~
"  vgraph verify-log [--overlay NAME] [--repo DIR] [--state-dir DIR] [--json]\n" ~
"  vgraph reconstruct <overlay> --out-dir DIR [--repo DIR] [--state-dir DIR] [--json]\n" ~
"  vgraph bench [--edits 50] [--state-dir DIR] [--json]\n" ~
"  vgraph --version | -V\n" ~
"  vgraph --help | -h | help\n" ~
"\n" ~
"Notes:\n" ~
"  - Default --state-dir lives outside <repo_root> (zero working-tree pollution).\n" ~
"  - flush --to-disk enforces per-version agent sign-off unless --force is passed."
    );
}

private struct ParsedArgs
{
    string[] positionals;
    string[string] opts;
    bool[string] flags;

    bool hasFlag(string k) const
    {
        return (k in flags) !is null;
    }

    string getOpt(string k, string fallback = "") const
    {
        auto p = k in opts;
        return p !is null ? *p : fallback;
    }
}

private ParsedArgs parseArgs(string[] args)
{
    ParsedArgs pa;
    static immutable string[] boolFlags = [
        "json", "delete", "to-disk", "require-signoff", "force", "async", "no-fsync",
        "help", "version"
    ];

    bool isBoolFlag(string name)
    {
        foreach (bf; boolFlags)
            if (name == bf)
                return true;
        return false;
    }

    size_t i = 0;
    while (i < args.length)
    {
        auto a = args[i];
        if (a == "--")
        {
            foreach (rest; args[i + 1 .. $])
                pa.positionals ~= rest;
            break;
        }
        if (a == "-h")
        {
            pa.flags["help"] = true;
            ++i;
            continue;
        }
        if (a == "-V")
        {
            pa.flags["version"] = true;
            ++i;
            continue;
        }
        if (a.startsWith("--"))
        {
            auto body_ = a[2 .. $];
            // Support --key=value as well as --key value.
            size_t eq = 0;
            bool hasEq = false;
            for (; eq < body_.length; ++eq)
            {
                if (body_[eq] == '=')
                {
                    hasEq = true;
                    break;
                }
            }
            if (hasEq)
            {
                pa.opts[body_[0 .. eq]] = body_[eq + 1 .. $];
                ++i;
                continue;
            }
            if (isBoolFlag(body_))
            {
                pa.flags[body_] = true;
                ++i;
                continue;
            }
            enforce!VgraphException(i + 1 < args.length, "Missing value for option --" ~ body_);
            pa.opts[body_] = args[i + 1];
            i += 2;
            continue;
        }
        pa.positionals ~= a;
        ++i;
    }
    return pa;
}

private void emitJson(const JSONValue j)
{
    writeln(j.toPrettyString());
}

private void emitError(bool asJson, string msg)
{
    if (asJson)
    {
        JSONValue j = JSONValue.emptyObject;
        j["ok"] = false;
        j["error"] = msg;
        writeln(j.toPrettyString());
    }
    else
    {
        stderr.writeln("error: ", msg);
    }
}

private int cmdInit(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    enforce!VgraphException(pa.positionals.length >= 1, "Usage: vgraph init <repo_root> [--state-dir DIR] [--json]");
    auto repoRoot = pa.positionals[0];
    auto stateDir = pa.getOpt("state-dir");

    auto ws = VgraphWorkspace.initWorkspace(repoRoot, stateDir);
    if (asJson)
    {
        JSONValue j = JSONValue.emptyObject;
        j["ok"] = true;
        j["repo_root"] = ws.repoRoot();
        j["state_dir"] = ws.stateDir();
        j["head_hash"] = ws.eventLog.headHash();
        j["event_count"] = ws.eventLog.entries.length;
        emitJson(j);
    }
    else
    {
        writeln("Initialized vgraph workspace");
        writeln("  repo_root: ", ws.repoRoot());
        writeln("  state_dir: ", ws.stateDir());
        writeln("  head_hash: ", ws.eventLog.headHash());
    }
    return 0;
}

private int cmdOverlay(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    enforce!VgraphException(pa.positionals.length >= 1,
        "Usage: vgraph overlay create|list|diff|drop|merge <name> [options]");
    auto sub = pa.positionals[0];
    auto stateDir = pa.getOpt("state-dir");
    auto repoRoot = pa.getOpt("repo");
    auto agent = pa.getOpt("agent", "agent");
    auto ws = VgraphWorkspace.open(stateDir, repoRoot);

    if (sub == "list")
    {
        auto names = ws.vfs.overlayNames();
        if (asJson)
        {
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = true;
            JSONValue arr = JSONValue.emptyArray;
            foreach (name; names)
            {
                auto ov = ws.vfs.overlays[name];
                JSONValue item = JSONValue.emptyObject;
                item["name"] = ov.name;
                item["parent_name"] = ov.parentName;
                item["base_version"] = ov.baseVersion;
                item["current_version"] = ov.currentVersion;
                item["flushed_version"] = ov.flushedVersion;
                item["dirty_count"] = ov.dirtyCount();
                item["entry_count"] = ov.entries.length;
                item["approved"] = ov.isApprovedForVersion(ov.currentVersion);
                arr.array ~= item;
            }
            j["overlays"] = arr;
            emitJson(j);
        }
        else
        {
            foreach (name; names)
            {
                auto ov = ws.vfs.overlays[name];
                writeln(format("%s (v%d, dirty=%d, entries=%d, approved=%s)",
                    ov.name, ov.currentVersion, ov.dirtyCount(), ov.entries.length,
                    ov.isApprovedForVersion(ov.currentVersion) ? "yes" : "no"));
            }
        }
        return 0;
    }

    enforce!VgraphException(pa.positionals.length >= 2,
        "Usage: vgraph overlay " ~ sub ~ " <name> [options]");
    auto name = pa.positionals[1];

    if (sub == "create")
    {
        auto parent = pa.getOpt("into", "base");
        auto ov = ws.createOverlay(name, parent, agent, true);
        ws.save();
        if (asJson)
        {
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = true;
            j["overlay"] = ov.name;
            j["parent"] = ov.parentName;
            j["base_version"] = ov.baseVersion;
            j["current_version"] = ov.currentVersion;
            emitJson(j);
        }
        else
        {
            writeln(format("Created overlay '%s' from '%s' (v%d)", ov.name, ov.parentName, ov.baseVersion));
        }
        return 0;
    }
    if (sub == "diff")
    {
        auto ov = ws.vfs.requireOverlay(name);
        auto dirty = ov.sortedEntries(true);
        auto gdiff = ws.graph.diffOverlay(name);
        auto alignIssues = ws.graph.checkAlignment(name, ov.entries);
        if (asJson)
        {
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = true;
            j["overlay"] = name;
            j["current_version"] = ov.currentVersion;
            j["flushed_version"] = ov.flushedVersion;
            j["approved"] = ov.isApprovedForVersion(ov.currentVersion);
            JSONValue files = JSONValue.emptyArray;
            foreach (ref e; dirty)
                files.array ~= e.toJson();
            j["vfs_dirty_entries"] = files;
            j["vgraph_diff"] = gdiff.toJson();
            JSONValue ai = JSONValue.emptyArray;
            foreach (ref issue; alignIssues)
                ai.array ~= issue.toJson();
            j["alignment_issues"] = ai;
            emitJson(j);
        }
        else
        {
            writeln(format("Overlay '%s' v%d (flushed=v%d, approved=%s, dirty=%d, alignment_issues=%d)",
                name, ov.currentVersion, ov.flushedVersion,
                ov.isApprovedForVersion(ov.currentVersion) ? "yes" : "no",
                dirty.length, alignIssues.length));
            foreach (ref e; dirty)
            {
                writeln(format("  %-6s %s (v%d, %d bytes, sha=%s)",
                    overlayOpName(e.op), e.relPath, e.version_, e.sizeBytes,
                    e.contentSha256.length >= 12 ? e.contentSha256[0 .. 12] : e.contentSha256));
            }
            writeln(format("  vgraph: +%d ~%d -%d nodes, +%d -%d edges",
                gdiff.addedNodes.length, gdiff.modifiedNodes.length, gdiff.deletedNodes.length,
                gdiff.addedEdges.length, gdiff.deletedEdges.length));
        }
        return 0;
    }
    if (sub == "drop")
    {
        ws.dropOverlay(name, agent, true);
        ws.save();
        if (asJson)
        {
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = true;
            j["dropped"] = name;
            emitJson(j);
        }
        else
        {
            writeln("Dropped overlay '", name, "' (target repo untouched)");
        }
        return 0;
    }
    if (sub == "merge")
    {
        auto target = pa.getOpt("into", "base");
        auto count = ws.mergeOverlay(name, target, agent, true);
        ws.save();
        auto dst = ws.vfs.requireOverlay(target);
        if (asJson)
        {
            JSONValue j = JSONValue.emptyObject;
            j["ok"] = true;
            j["merged_overlay"] = name;
            j["target"] = target;
            j["merged_entries"] = count;
            j["target_version"] = dst.currentVersion;
            emitJson(j);
        }
        else
        {
            writeln(format("Merged %d dirty entries from '%s' into '%s' (now v%d; target disk untouched until flush)",
                count, name, target, dst.currentVersion));
        }
        return 0;
    }

    throw new VgraphException("Unknown overlay subcommand: " ~ sub);
}

private int cmdEdit(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    enforce!VgraphException(pa.positionals.length >= 2,
        "Usage: vgraph edit <overlay> <rel_path> (--from-file F | --content S | --delete) [--agent ID] [--json]");
    auto overlayName = pa.positionals[0];
    auto relPath = pa.positionals[1];
    auto stateDir = pa.getOpt("state-dir");
    auto repoRoot = pa.getOpt("repo");
    auto agent = pa.getOpt("agent", "agent");
    auto toolSummary = pa.getOpt("tool-summary");
    auto proseRef = pa.getOpt("prose-ref");

    const hasFrom = ("from-file" in pa.opts) !is null;
    const hasContent = ("content" in pa.opts) !is null;
    const hasDelete = pa.hasFlag("delete");
    const modeCount = (hasFrom ? 1 : 0) + (hasContent ? 1 : 0) + (hasDelete ? 1 : 0);
    enforce!VgraphException(modeCount == 1,
        "Specify exactly one of --from-file, --content, or --delete.");

    auto ws = VgraphWorkspace.open(stateDir, repoRoot);
    EditResult res;
    if (hasDelete)
    {
        res = ws.removePath(overlayName, relPath, agent, toolSummary, proseRef, true, true);
    }
    else
    {
        ubyte[] bytes;
        if (hasFrom)
        {
            auto srcFile = pa.getOpt("from-file");
            enforce!VgraphException(exists(srcFile), "Source file not found: " ~ srcFile);
            bytes = readAllBytes(srcFile);
        }
        else
        {
            bytes = (cast(const(ubyte)[]) pa.getOpt("content")).dup;
        }
        res = ws.edit(overlayName, relPath, bytes, agent, toolSummary, proseRef, true, true);
    }
    ws.save();

    if (asJson)
    {
        JSONValue j = JSONValue.emptyObject;
        j["ok"] = true;
        j["overlay"] = res.overlay;
        j["rel_path"] = res.relPath;
        j["op"] = overlayOpName(res.op);
        j["snapshot_version"] = res.snapshotVersion;
        j["base_sha256"] = res.baseSha256;
        j["prev_sha256"] = res.prevSha256;
        j["content_sha256"] = res.newSha256;
        j["size_bytes"] = res.sizeBytes;
        j["dedup_hit"] = res.dedupHit;
        j["agent_id"] = res.agentId;
        j["event_head_hash"] = ws.eventLog.headHash();
        emitJson(j);
    }
    else
    {
        writeln(format("%s %s in '%s' (v%d, %d bytes, dedup=%s, sha=%s)",
            overlayOpName(res.op), res.relPath, res.overlay, res.snapshotVersion,
            res.sizeBytes, res.dedupHit ? "hit" : "miss",
            res.newSha256.length >= 12 ? res.newSha256[0 .. 12] : "(deleted)"));
    }
    return 0;
}

private int cmdSignoff(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    enforce!VgraphException(pa.positionals.length >= 1,
        "Usage: vgraph signoff <overlay> --agent ID [--status approved|rejected] [--note S] [--json]");
    auto overlayName = pa.positionals[0];
    auto agent = pa.getOpt("agent");
    enforce!VgraphException(agent.length > 0, "--agent ID is required for signoff.");
    auto statusStr = pa.getOpt("status", "approved");
    SignoffStatus st;
    enforce!VgraphException(parseSignoffStatus(statusStr, st),
        "Invalid --status '" ~ statusStr ~ "'; expected 'approved' or 'rejected'.");
    auto note = pa.getOpt("note");
    auto ws = VgraphWorkspace.open(pa.getOpt("state-dir"), pa.getOpt("repo"));

    auto rec = ws.signoff(overlayName, agent, st, note, true);
    ws.save();

    if (asJson)
    {
        JSONValue j = rec.toJson();
        j["ok"] = true;
        j["overlay"] = overlayName;
        emitJson(j);
    }
    else
    {
        writeln(format("Recorded %s sign-off for '%s' v%d by %s",
            signoffStatusName(rec.status), overlayName, rec.snapshotVersion, rec.agentId));
    }
    return 0;
}

private int cmdFlush(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    enforce!VgraphException(pa.positionals.length >= 1,
        "Usage: vgraph flush <overlay> --to-disk [--require-signoff] [--force] [--async] [--json]");
    auto overlayName = pa.positionals[0];
    enforce!VgraphException(pa.hasFlag("to-disk"),
        "Pass --to-disk to explicitly materialize overlay changes to the target repo.");

    const force = pa.hasFlag("force");
    // Safe default: sign-off is required unless --force is explicitly provided.
    const requireSignoff = force ? false : true;
    const useAsync = pa.hasFlag("async");
    const doFsync = !pa.hasFlag("no-fsync");

    auto ws = VgraphWorkspace.open(pa.getOpt("state-dir"), pa.getOpt("repo"));
    scope (exit) ws.stopAsyncWriter();
    auto res = ws.flush(overlayName, requireSignoff, force, useAsync, doFsync, true);
    ws.save();

    if (asJson)
    {
        JSONValue j = JSONValue.emptyObject;
        j["ok"] = true;
        j["tier"] = tierName(res.tier);
        j["async"] = res.asyncMode;
        j["written_files"] = res.writtenFiles;
        j["deleted_files"] = res.deletedFiles;
        j["fsync_calls"] = res.fsyncCalls;
        j["stale_rejected"] = res.staleRejected;
        j["timestamp"] = res.timestamp;
        j["conversion_schema"] = res.schema.toJson();
        emitJson(j);
    }
    else
    {
        writeln(format("Flushed '%s' v%d to %s (written=%d, deleted=%d, fsync=%d, stale_rejected=%d, async=%s)",
            overlayName, res.schema.snapshotVersion, ws.repoRoot(),
            res.writtenFiles, res.deletedFiles, res.fsyncCalls, res.staleRejected,
            res.asyncMode ? "true" : "false"));
    }
    return 0;
}

private int cmdVerifyLog(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    auto overlayFilter = pa.getOpt("overlay");
    auto ws = VgraphWorkspace.open(pa.getOpt("state-dir"), pa.getOpt("repo"));
    auto res = ws.verifyLog(overlayFilter);

    if (asJson)
    {
        emitJson(res.toJson());
    }
    else
    {
        writeln(format("verify-log: %s (entries=%d, head=%s, errors=%d, alignment_issues=%d)",
            res.ok ? "OK" : "FAILED", res.entryCount,
            res.headHash.length >= 12 ? res.headHash[0 .. 12] : res.headHash,
            res.errors.length, res.alignmentIssues.length));
        writeln(format("  tiers: ephemeral_ram=%d, hash_and_chat_journal=%d, flushed_snapshot=%d",
            res.ephemeralCount, res.journaledCount, res.flushedCount));
        foreach (er; res.errors)
            stderr.writeln("  ERROR: ", er);
        foreach (ai; res.alignmentIssues)
            stderr.writeln("  ALIGN: [", ai.kind, "] ", ai.overlay, ":", ai.relPath, " - ", ai.detail);
    }
    return res.ok ? 0 : 1;
}

private int cmdReconstruct(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    enforce!VgraphException(pa.positionals.length >= 1,
        "Usage: vgraph reconstruct <overlay> --out-dir DIR [--repo DIR] [--state-dir DIR] [--json]");
    auto overlayName = pa.positionals[0];
    auto outDir = pa.getOpt("out-dir");
    enforce!VgraphException(outDir.length > 0, "--out-dir DIR is required for reconstruct.");

    auto ws = VgraphWorkspace.open(pa.getOpt("state-dir"), pa.getOpt("repo"));
    auto res = ws.reconstruct(overlayName, outDir);

    if (asJson)
    {
        emitJson(res.toJson());
    }
    else
    {
        writeln(format("reconstruct '%s' -> %s (exact_all=%s, exact=%d, diverged=%d, unrecoverable=%d, unverified=%d)",
            res.overlay, res.outDir, res.exactAll ? "true" : "false",
            res.exactMatches, res.divergedCount, res.unrecoverableCount, res.unverifiedCount));
        foreach (ref p; res.paths)
            writeln(format("  %-24s %s (%s)", p.status, p.path, p.reason));
    }
    return (res.divergedCount == 0 && res.unrecoverableCount == 0) ? 0 : 1;
}

private int cmdBench(string[] rest)
{
    auto pa = parseArgs(rest);
    const asJson = pa.hasFlag("json");
    auto edits = pa.getOpt("edits", "50").to!size_t;
    auto scratchDir = pa.getOpt("state-dir");

    auto br = runBenchmark(edits, scratchDir);
    if (asJson)
    {
        JSONValue j = br.toJson();
        j["ok"] = br.overlayIntegrityOk;
        emitJson(j);
    }
    else
    {
        writeln(format("vgraph bench (%d edits across %d files)", br.edits, br.filesTouched));
        writeln(format("  RAM VFS+Vgraph batch: %.3f ms total (edits=%.3f ms, flush=%.3f ms, flushes=%d, fsyncs=%d, files_written=%d)",
            br.ramBatchTotalMs, br.ramEditsMs, br.ramFlushMs,
            br.ramFlushCount, br.ramFsyncCount, br.ramFilesWritten));
        writeln(format("  Direct real-disk writes: %.3f ms total (writes=%d, fsyncs=%d)",
            br.diskDirectTotalMs, br.diskWriteCount, br.diskFsyncCount));
        writeln(format("  Speedup: %.2fx | unique_blobs=%d | dedup_hits=%d",
            br.speedupFactor, br.uniqueBlobs, br.dedupHits));
        writeln(format("  Integrity: overlay=%s log_verify=%s alignment=%s final_hashes_match=%s",
            br.overlayIntegrityOk ? "OK" : "FAIL",
            br.logVerifyOk ? "OK" : "FAIL",
            br.alignmentOk ? "OK" : "FAIL",
            br.finalHashesMatch ? "OK" : "FAIL"));
    }
    return br.overlayIntegrityOk ? 0 : 1;
}

import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow;

int main(string[] args)
{
    CliLaunchSpec spec;
    spec.toolName = "vgraph";
    return runCliWithLaunchWindow(spec, () => runVgraphCli(args));
}

int runVgraphCli(string[] args)
{
    bool wantJson = false;
    foreach (a; args)
        if (a == "--json")
            wantJson = true;

    try
    {
        if (args.length < 2)
        {
            printUsage();
            return 0;
        }
        auto cmd = args[1];
        auto rest = args[2 .. $];
        if (cmd == "--help" || cmd == "-h" || cmd == "help")
        {
            printUsage();
            return 0;
        }
        if (cmd == "--version" || cmd == "-V" || cmd == "version")
        {
            writeln("vgraph ", VGRAPH_VERSION);
            return 0;
        }
        if (cmd == "init")        return cmdInit(rest);
        if (cmd == "overlay")     return cmdOverlay(rest);
        if (cmd == "edit")        return cmdEdit(rest);
        if (cmd == "signoff")     return cmdSignoff(rest);
        if (cmd == "flush")       return cmdFlush(rest);
        if (cmd == "verify-log")  return cmdVerifyLog(rest);
        if (cmd == "reconstruct") return cmdReconstruct(rest);
        if (cmd == "bench")       return cmdBench(rest);

        throw new VgraphException("Unknown command: " ~ cmd ~ " (run `vgraph --help`)");
    }
    catch (Exception ex)
    {
        emitError(wantJson, ex.msg);
        return 1;
    }
}
