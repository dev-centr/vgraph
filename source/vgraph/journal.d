module vgraph.journal;

import std.algorithm.comparison : max, min;
import std.algorithm.sorting : sort;
import std.base64 : Base64;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, isFile, mkdirRecurse, remove;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.stdio : File;
import std.string : indexOf, splitLines, startsWith, strip;
import vgraph.eventlog : EventLog;
import vgraph.types;

/// Exact line splitter preserving `\r` bytes and recording trailing newline presence.
/// Guarantees byte-exact SHA-256 round-tripping for LF and CRLF files alike.
string[] splitLinesExact(string text, out bool trailingNewline) pure @safe
{
    if (text.length == 0)
    {
        trailingNewline = false;
        return null;
    }
    trailingNewline = (text[$ - 1] == '\n');
    string body_ = trailingNewline ? text[0 .. $ - 1] : text;
    if (body_.length == 0)
        return [""];

    string[] lines;
    size_t start = 0;
    for (size_t i = 0; i < body_.length; ++i)
    {
        if (body_[i] == '\n')
        {
            lines ~= body_[start .. i];
            start = i + 1;
        }
    }
    lines ~= body_[start .. $];
    return lines;
}

/// Reassemble exact text from lines and trailing-newline flag.
string joinLinesExact(const string[] lines, bool trailingNewline) pure @safe
{
    if (lines.length == 0)
        return "";
    string out_ = lines[0];
    foreach (line; lines[1 .. $])
        out_ ~= "\n" ~ line;
    if (trailingNewline)
        out_ ~= "\n";
    return out_;
}

/// Generate a deterministic unified diff between two UTF-8 text snapshots.
/// Preserves exact bytes (including missing trailing newline markers and CRLF).
string generateUnifiedPatch(string beforeText, string afterText, string relPath, size_t contextLines = 3)
{
    bool beforeNl, afterNl;
    auto a = splitLinesExact(beforeText, beforeNl);
    auto b = splitLinesExact(afterText, afterNl);

    // Special exact header for empty-to-empty or newline-only transitions.
    if (a.length == 0 && b.length == 0)
    {
        return "--- a/" ~ relPath ~ "\n+++ b/" ~ relPath ~ "\n@@ -0,0 +0,0 @@\n";
    }

    // Fast prefix/suffix trimming keeps large files linear.
    size_t prefix = 0;
    const minLen = min(a.length, b.length);
    while (prefix < minLen && a[prefix] == b[prefix])
        ++prefix;

    size_t suffix = 0;
    while (suffix < (minLen - prefix)
           && a[$ - 1 - suffix] == b[$ - 1 - suffix])
        ++suffix;

    // Handle pure trailing-newline toggle on identical lines.
    if (prefix == a.length && prefix == b.length && beforeNl != afterNl)
    {
        const lastIdx = a.length - 1;
        const start1 = lastIdx + 1;
        string p = "--- a/" ~ relPath ~ "\n+++ b/" ~ relPath ~ "\n";
        p ~= "@@ -" ~ start1.to!string ~ ",1 +" ~ start1.to!string ~ ",1 @@\n";
        p ~= "-" ~ a[lastIdx] ~ "\n";
        if (!beforeNl) p ~= "\\ No newline at end of file\n";
        p ~= "+" ~ b[lastIdx] ~ "\n";
        if (!afterNl) p ~= "\\ No newline at end of file\n";
        return p;
    }

    const aMidStart = prefix;
    const aMidEnd = a.length - suffix;
    const bMidStart = prefix;
    const bMidEnd = b.length - suffix;

    // Build hunk range including surrounding context (keeping hunk exact and self-contained).
    const ctxStart = prefix > contextLines ? prefix - contextLines : 0;
    const aCtxEnd = min(a.length, aMidEnd + contextLines);
    const bCtxEnd = min(b.length, bMidEnd + contextLines);

    const aCount = aCtxEnd - ctxStart;
    const bCount = bCtxEnd - ctxStart;
    const aStart1 = aCount == 0 ? ctxStart : ctxStart + 1;
    const bStart1 = bCount == 0 ? ctxStart : ctxStart + 1;

    string patch = "--- a/" ~ relPath ~ "\n+++ b/" ~ relPath ~ "\n";
    patch ~= "@@ -" ~ aStart1.to!string ~ "," ~ aCount.to!string
           ~ " +" ~ bStart1.to!string ~ "," ~ bCount.to!string ~ " @@\n";

    // Leading context.
    foreach (i; ctxStart .. aMidStart)
        patch ~= " " ~ a[i] ~ "\n";

    // Changed middle (use LCS when bounded; fallback to clean delete+add block otherwise).
    const n = aMidEnd - aMidStart;
    const m = bMidEnd - bMidStart;
    if (n * m <= 200_000 && n > 0 && m > 0)
    {
        auto cols = m + 1;
        auto dp = new uint[]((n + 1) * cols);
        for (size_t i = n; i > 0; --i)
        {
            for (size_t j = m; j > 0; --j)
            {
                if (a[aMidStart + i - 1] == b[bMidStart + j - 1])
                    dp[(i - 1) * cols + (j - 1)] = dp[i * cols + j] + 1;
                else
                    dp[(i - 1) * cols + (j - 1)] = max(dp[i * cols + (j - 1)], dp[(i - 1) * cols + j]);
            }
        }
        size_t i = 0, j = 0;
        while (i < n || j < m)
        {
            if (i < n && j < m && a[aMidStart + i] == b[bMidStart + j])
            {
                patch ~= " " ~ a[aMidStart + i] ~ "\n";
                ++i; ++j;
            }
            else if (i < n && (j == m || dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)]))
            {
                const isLastA = (aMidStart + i == a.length - 1);
                patch ~= "-" ~ a[aMidStart + i] ~ "\n";
                if (isLastA && !beforeNl)
                    patch ~= "\\ No newline at end of file\n";
                ++i;
            }
            else
            {
                const isLastB = (bMidStart + j == b.length - 1);
                patch ~= "+" ~ b[bMidStart + j] ~ "\n";
                if (isLastB && !afterNl)
                    patch ~= "\\ No newline at end of file\n";
                ++j;
            }
        }
    }
    else
    {
        foreach (i; aMidStart .. aMidEnd)
        {
            patch ~= "-" ~ a[i] ~ "\n";
            if (i == a.length - 1 && !beforeNl)
                patch ~= "\\ No newline at end of file\n";
        }
        foreach (j; bMidStart .. bMidEnd)
        {
            patch ~= "+" ~ b[j] ~ "\n";
            if (j == b.length - 1 && !afterNl)
                patch ~= "\\ No newline at end of file\n";
        }
    }

    // Trailing context (note newline state can differ on the very last line).
    foreach (k; 0 .. (aCtxEnd - aMidEnd))
    {
        const idxA = aMidEnd + k;
        const idxB = bMidEnd + k;
        const isLastA = (idxA == a.length - 1);
        const isLastB = (idxB == b.length - 1);
        if (isLastA && isLastB && beforeNl != afterNl)
        {
            patch ~= "-" ~ a[idxA] ~ "\n";
            if (!beforeNl) patch ~= "\\ No newline at end of file\n";
            patch ~= "+" ~ b[idxB] ~ "\n";
            if (!afterNl) patch ~= "\\ No newline at end of file\n";
        }
        else
        {
            patch ~= " " ~ a[idxA] ~ "\n";
            if (isLastA && !beforeNl && isLastB && !afterNl)
                patch ~= "\\ No newline at end of file\n";
        }
    }
    return patch;
}

private bool parseHunkHeader(string line, out size_t oldStart, out size_t oldCount,
                             out size_t newStart, out size_t newCount) pure @safe
{
    if (!line.startsWith("@@ -"))
        return false;
    auto rest = line[4 .. $];
    auto spacePos = rest.indexOf(' ');
    if (spacePos < 0)
        return false;
    auto oldPart = rest[0 .. spacePos];
    auto afterOld = rest[spacePos + 1 .. $];
    if (!afterOld.startsWith("+"))
        return false;
    auto endPos = afterOld.indexOf(" @@");
    if (endPos < 0)
        return false;
    auto newPart = afterOld[1 .. endPos];

    static bool parsePair(string part, out size_t start, out size_t count) pure @safe
    {
        auto comma = part.indexOf(',');
        try
        {
            if (comma < 0)
            {
                start = part.to!size_t;
                count = 1;
            }
            else
            {
                start = part[0 .. comma].to!size_t;
                count = part[comma + 1 .. $].to!size_t;
            }
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }

    return parsePair(oldPart, oldStart, oldCount) && parsePair(newPart, newStart, newCount);
}

/// Strictly apply a unified patch emitted by `generateUnifiedPatch`.
/// Fails cleanly with a diagnostic if context/removed lines do not match `beforeText`.
bool applyUnifiedPatch(string beforeText, string patch, out string afterText, out string err)
{
    if (patch.length == 0)
    {
        err = "Empty patch payload.";
        return false;
    }

    bool dummy;
    auto pLines = splitLinesExact(patch, dummy);
    bool beforeNl;
    auto oldLines = splitLinesExact(beforeText, beforeNl);
    bool afterNl = beforeNl;

    size_t idx = 0;
    while (idx < pLines.length && (pLines[idx].startsWith("--- ") || pLines[idx].startsWith("+++ ")))
        ++idx;

    if (idx >= pLines.length || !pLines[idx].startsWith("@@ "))
    {
        err = "Patch missing unified hunk header ('@@ ... @@').";
        return false;
    }

    string[] result;
    size_t oldCursor = 0;
    bool sawNewlineMarkerOnPlus = false;
    bool sawAnyLineOut = false;
    bool sawAddedOrContext = false;

    while (idx < pLines.length)
    {
        auto header = pLines[idx];
        if (!header.startsWith("@@ "))
        {
            err = "Unexpected line outside hunk: " ~ header;
            return false;
        }
        size_t oldStart, oldCount, newStart, newCount;
        if (!parseHunkHeader(header, oldStart, oldCount, newStart, newCount))
        {
            err = "Malformed hunk header: " ~ header;
            return false;
        }
        ++idx;

        const targetOldIdx = oldCount == 0 ? oldStart : (oldStart > 0 ? oldStart - 1 : 0);
        if (targetOldIdx > oldLines.length)
        {
            err = "Hunk offset beyond base line count (" ~ targetOldIdx.to!string
                ~ " > " ~ oldLines.length.to!string ~ ").";
            return false;
        }
        while (oldCursor < targetOldIdx)
        {
            result ~= oldLines[oldCursor];
            ++oldCursor;
            sawAnyLineOut = true;
        }

        char lastKind = 0;
        while (idx < pLines.length && !pLines[idx].startsWith("@@ "))
        {
            auto hl = pLines[idx];
            ++idx;
            if (hl.length == 0)
                continue;
            if (hl == "\\ No newline at end of file")
            {
                if (lastKind == '+' || lastKind == ' ')
                {
                    afterNl = false;
                    sawNewlineMarkerOnPlus = true;
                }
                continue;
            }
            const tag = hl[0];
            auto content = hl[1 .. $];
            if (tag == ' ')
            {
                if (oldCursor >= oldLines.length || oldLines[oldCursor] != content)
                {
                    err = "Context mismatch at base line " ~ (oldCursor + 1).to!string;
                    return false;
                }
                result ~= content;
                ++oldCursor;
                lastKind = ' ';
                sawAnyLineOut = true;
                sawAddedOrContext = true;
            }
            else if (tag == '-')
            {
                if (oldCursor >= oldLines.length || oldLines[oldCursor] != content)
                {
                    err = "Removal mismatch at base line " ~ (oldCursor + 1).to!string;
                    return false;
                }
                ++oldCursor;
                lastKind = '-';
            }
            else if (tag == '+')
            {
                result ~= content;
                lastKind = '+';
                sawAnyLineOut = true;
                sawAddedOrContext = true;
                afterNl = true;
            }
            else
            {
                err = "Unknown hunk tag '" ~ hl[0 .. 1] ~ "' in patch.";
                return false;
            }
        }
    }

    if (oldCursor < oldLines.length)
    {
        while (oldCursor < oldLines.length)
        {
            result ~= oldLines[oldCursor];
            ++oldCursor;
            sawAnyLineOut = true;
        }
        afterNl = beforeNl;
    }

    if (sawNewlineMarkerOnPlus && !sawAddedOrContext)
        afterNl = false;
    if (!sawAnyLineOut)
        afterText = "";
    else
        afterText = joinLinesExact(result, afterNl);
    return true;
}

/// Structured chat-delta journal entry combining machine-applicable patch data
/// with human/agent prose references.
struct JournalEntry
{
    ulong journalSeq;
    string eventId;
    string overlay;
    ulong snapshotVersion;
    string timestamp;
    string agentId;
    string path;
    string op;
    string beforeHash;
    string afterHash;
    string patch;
    string patchStatus; // complete | omitted | binary_base64 | binary_omitted
    string toolSummary;
    string proseRef;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["journal_seq"] = journalSeq;
        j["event_id"] = eventId;
        j["overlay"] = overlay;
        j["snapshot_version"] = snapshotVersion;
        j["timestamp"] = timestamp;
        j["agent_id"] = agentId;
        j["path"] = path;
        j["op"] = op;
        j["before_hash"] = beforeHash;
        j["after_hash"] = afterHash;
        j["patch"] = patch;
        j["patch_status"] = patchStatus;
        j["tool_summary"] = toolSummary;
        j["prose_ref"] = proseRef;
        return j;
    }

    static bool tryFromJson(const ref JSONValue j, out JournalEntry e, out string err)
    {
        if (j.type != JSONType.object)
        {
            err = "Journal line is not a JSON object.";
            return false;
        }
        e.journalSeq = jsonGetUlong(j, "journal_seq");
        e.eventId = jsonGetStr(j, "event_id");
        e.overlay = jsonGetStr(j, "overlay");
        e.snapshotVersion = jsonGetUlong(j, "snapshot_version");
        e.timestamp = jsonGetStr(j, "timestamp");
        e.agentId = jsonGetStr(j, "agent_id");
        e.path = jsonGetStr(j, "path");
        e.op = jsonGetStr(j, "op");
        e.beforeHash = jsonGetStr(j, "before_hash");
        e.afterHash = jsonGetStr(j, "after_hash");
        e.patch = jsonGetStr(j, "patch");
        e.patchStatus = jsonGetStr(j, "patch_status", "complete");
        e.toolSummary = jsonGetStr(j, "tool_summary");
        e.proseRef = jsonGetStr(j, "prose_ref");
        return true;
    }
}

/// Append-only reconstructive chat-delta journal (JSONL).
final class JournalStore
{
    string journalPath;
    JournalEntry[] entries;
    string[] loadErrors;

    this(string journalPath = "")
    {
        this.journalPath = journalPath;
    }

    JournalEntry append(string eventId, string overlay, ulong snapshotVersion,
                        string agentId, string path, string op,
                        string beforeHash, string afterHash,
                        string patch, string patchStatus,
                        string toolSummary, string proseRef,
                        bool persist = true)
    {
        JournalEntry e;
        e.journalSeq = entries.length + 1;
        e.eventId = eventId;
        e.overlay = overlay;
        e.snapshotVersion = snapshotVersion;
        e.timestamp = utcTimestamp();
        e.agentId = agentId;
        e.path = path;
        e.op = op;
        e.beforeHash = beforeHash;
        e.afterHash = afterHash;
        e.patch = patch;
        e.patchStatus = patchStatus;
        e.toolSummary = toolSummary;
        e.proseRef = proseRef;
        entries ~= e;

        if (persist && journalPath.length > 0)
        {
            auto parent = dirName(journalPath);
            if (parent.length > 0 && !exists(parent))
                mkdirRecurse(parent);
            auto f = File(journalPath, "ab");
            scope (exit) f.close();
            f.rawWrite(cast(const(ubyte)[]) (e.toJson().toString() ~ "\n"));
            f.flush();
        }
        return e;
    }

    static JournalStore load(string path)
    {
        auto store = new JournalStore(path);
        if (!exists(path))
            return store;
        auto raw = readTextUtf8(path);
        size_t lineNo = 0;
        foreach (rawLine; raw.splitLines())
        {
            ++lineNo;
            auto line = rawLine.strip();
            if (line.length == 0)
                continue;
            try
            {
                auto j = parseJSON(line);
                JournalEntry e;
                string err;
                if (!JournalEntry.tryFromJson(j, e, err))
                {
                    store.loadErrors ~= "Line " ~ lineNo.to!string ~ ": " ~ err;
                    continue;
                }
                store.entries ~= e;
            }
            catch (JSONException ex)
            {
                store.loadErrors ~= "Line " ~ lineNo.to!string ~ ": invalid JSON (" ~ ex.msg ~ ")";
            }
        }
        return store;
    }
}

/// Encode binary bytes as a structured base64 journal payload when opted in.
string encodeBinaryPatch(const(ubyte)[] data)
{
    return "binary-base64:" ~ cast(string) Base64.encode(data);
}

/// Reconstructed status of a single overlay path.
struct ReconstructPathReport
{
    string path;
    string status; // exact_match | diverged | unrecoverable | reconstructed_unverified
    string op;
    string expectedHash;
    string actualHash;
    string reason;
    string[] proseRefs;
    size_t replayedSteps;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["path"] = path;
        j["status"] = status;
        j["op"] = op;
        j["expected_hash"] = expectedHash;
        j["actual_hash"] = actualHash;
        j["reason"] = reason;
        JSONValue pr = JSONValue.emptyArray;
        foreach (r; proseRefs)
            pr.array ~= JSONValue(r);
        j["prose_refs"] = pr;
        j["replayed_steps"] = replayedSteps;
        return j;
    }
}

/// Aggregate result of reconstructing an overlay strictly from base disk + chat journal.
struct ReconstructResult
{
    string overlay;
    string baseRepoRoot;
    string outDir;
    bool exactAll;
    size_t exactMatches;
    size_t divergedCount;
    size_t unrecoverableCount;
    size_t unverifiedCount;
    ReconstructPathReport[] paths;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["overlay"] = overlay;
        j["base_repo_root"] = baseRepoRoot;
        j["out_dir"] = outDir;
        j["exact_all"] = exactAll;
        j["exact_matches"] = exactMatches;
        j["diverged"] = divergedCount;
        j["unrecoverable"] = unrecoverableCount;
        j["unverified"] = unverifiedCount;
        JSONValue arr = JSONValue.emptyArray;
        foreach (p; paths)
            arr.array ~= p.toJson();
        j["paths"] = arr;
        return j;
    }
}

private struct ReconState
{
    bool loaded;
    bool exists_;
    bool deleted;
    bool unrecoverable;
    string failReason;
    ubyte[] bytes;
    string lastOp;
    string[] proseRefs;
    size_t steps;
}

/// Replay journal deltas strictly from `baseRepoRoot` (never consulting RAM VFS blobs!)
/// into `outDir`, validating every resulting digest against `eventLog`.
/// Honestly reports exact matches vs. diverged vs. unrecoverable paths.
ReconstructResult reconstructFromJournal(string overlayName,
                                         string baseRepoRoot,
                                         const JournalStore journal,
                                         const EventLog eventLog,
                                         string outDir)
{
    auto normBase = normalizeAbsDir(baseRepoRoot);
    auto normOut = normalizeAbsDir(outDir);
    if (!exists(normOut))
        mkdirRecurse(normOut);

    auto expected = eventLog !is null ? eventLog.expectedPathsForOverlay(overlayName) : null;
    ReconState[string] states;

    void ensureBaseLoaded(string relPath, ref ReconState st)
    {
        if (st.loaded)
            return;
        st.loaded = true;
        auto baseFile = buildPath(normBase, relPath);
        if (exists(baseFile) && isFile(baseFile))
        {
            st.exists_ = true;
            st.bytes = readAllBytes(baseFile);
        }
        else
        {
            st.exists_ = false;
            st.bytes = null;
        }
    }

    // Collect relevant journal entries in strictly ascending journalSeq order.
    JournalEntry[] relevant;
    foreach (ref je; journal.entries)
    {
        if (je.overlay == overlayName)
            relevant ~= je;
    }
    sort!((a, b) => a.journalSeq < b.journalSeq)(relevant);

    foreach (ref je; relevant)
    {
        if (je.path.length == 0)
            continue;
        auto pSt = je.path in states;
        if (pSt is null)
        {
            states[je.path] = ReconState.init;
            pSt = je.path in states;
        }
        ensureBaseLoaded(je.path, *pSt);
        ++pSt.steps;
        pSt.lastOp = je.op;
        if (je.proseRef.length > 0)
            pSt.proseRefs ~= je.proseRef;

        if (pSt.unrecoverable)
            continue;

        // Check before_hash compatibility when journal specifies one.
        const currentDigest = pSt.exists_ && !pSt.deleted ? sha256Hex(pSt.bytes) : "";
        if (je.beforeHash.length > 0 && je.beforeHash != currentDigest)
        {
            pSt.unrecoverable = true;
            pSt.failReason = "before_hash mismatch before seq " ~ je.journalSeq.to!string
                ~ " (expected " ~ je.beforeHash ~ ", have " ~ currentDigest ~ ")";
            continue;
        }

        if (je.op == "delete")
        {
            pSt.exists_ = false;
            pSt.deleted = true;
            pSt.bytes = null;
            continue;
        }

        if (je.patchStatus == "omitted" || je.patchStatus == "binary_omitted")
        {
            pSt.unrecoverable = true;
            pSt.failReason = "Unpersisted bytes: journal patch_status='" ~ je.patchStatus
                ~ "' at seq " ~ je.journalSeq.to!string;
            continue;
        }

        if (je.patchStatus == "binary_base64")
        {
            if (!je.patch.startsWith("binary-base64:"))
            {
                pSt.unrecoverable = true;
                pSt.failReason = "Malformed binary_base64 patch at seq " ~ je.journalSeq.to!string;
                continue;
            }
            try
            {
                pSt.bytes = Base64.decode(je.patch["binary-base64:".length .. $]);
                pSt.exists_ = true;
                pSt.deleted = false;
            }
            catch (Exception ex)
            {
                pSt.unrecoverable = true;
                pSt.failReason = "Base64 decode failed: " ~ ex.msg;
            }
            continue;
        }

        string beforeText = pSt.exists_ && !pSt.deleted ? cast(string) pSt.bytes.idup : "";
        string afterText, err;
        if (!applyUnifiedPatch(beforeText, je.patch, afterText, err))
        {
            pSt.unrecoverable = true;
            pSt.failReason = "Patch apply failed at seq " ~ je.journalSeq.to!string ~ ": " ~ err;
            continue;
        }
        pSt.bytes = (cast(const(ubyte)[]) afterText).dup;
        pSt.exists_ = true;
        pSt.deleted = false;
    }

    // Include any event-logged paths that had ZERO journal records (unrecoverable gaps!).
    bool[string] allPathsSet;
    foreach (k; states.byKey)
        allPathsSet[k] = true;
    if (expected !is null)
        foreach (k; expected.byKey)
            allPathsSet[k] = true;

    string[] allPaths = allPathsSet.keys;
    sort(allPaths);

    ReconstructResult res;
    res.overlay = overlayName;
    res.baseRepoRoot = normBase;
    res.outDir = normOut;

    foreach (relPath; allPaths)
    {
        ReconstructPathReport rep;
        rep.path = relPath;

        auto pExp = expected !is null ? (relPath in expected) : null;
        if (pExp !is null)
            rep.expectedHash = pExp.contentSha256;

        auto pSt = relPath in states;
        if (pSt is null)
        {
            rep.status = "unrecoverable";
            rep.op = pExp !is null ? pExp.op : "";
            rep.reason = "No journal delta recorded for event-logged path.";
            ++res.unrecoverableCount;
            res.paths ~= rep;
            continue;
        }

        rep.op = pSt.lastOp;
        rep.proseRefs = pSt.proseRefs.dup;
        rep.replayedSteps = pSt.steps;

        if (pSt.unrecoverable)
        {
            rep.status = "unrecoverable";
            rep.reason = pSt.failReason;
            ++res.unrecoverableCount;
            res.paths ~= rep;
            continue;
        }

        rep.actualHash = pSt.deleted ? "" : sha256Hex(pSt.bytes);

        if (pExp !is null)
        {
            if (rep.actualHash == rep.expectedHash)
            {
                rep.status = "exact_match";
                rep.reason = "SHA-256 matches hash-chained event log.";
                ++res.exactMatches;
            }
            else
            {
                rep.status = "diverged";
                rep.reason = "Reconstructed SHA-256 does not match hash-chained event log.";
                ++res.divergedCount;
            }
        }
        else
        {
            rep.status = "reconstructed_unverified";
            rep.reason = "Replayed from journal without matching event log expectation.";
            ++res.unverifiedCount;
        }

        // Write materialized output strictly into outDir (never baseRepoRoot).
        auto outTarget = buildPath(normOut, relPath);
        if (pSt.deleted)
        {
            if (exists(outTarget) && isFile(outTarget))
                remove(outTarget);
        }
        else
        {
            atomicWriteFile(outTarget, pSt.bytes, false);
        }

        res.paths ~= rep;
    }

    res.exactAll = (res.divergedCount == 0 && res.unrecoverableCount == 0 && res.unverifiedCount == 0);
    return res;
}
