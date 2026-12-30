module vgraph.eventlog;

import std.algorithm.sorting : sort;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, mkdirRecurse;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.stdio : File;
import std.string : splitLines, strip;
import vgraph.graph : AlignmentIssue, VgraphEngine;
import vgraph.types;
import vgraph.vfs : OverlayState;

/// Single immutable record in the append-only SHA-256 hash-chained event log.
struct EventEntry
{
    ulong seq;
    string eventId;
    string timestamp;
    string overlay;
    ulong snapshotVersion;
    string agentId;
    string op;
    string path;
    string contentSha256;
    DurabilityTier tier;
    string prevHash;
    string entryHash;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["seq"] = seq;
        j["event_id"] = eventId;
        j["timestamp"] = timestamp;
        j["overlay"] = overlay;
        j["snapshot_version"] = snapshotVersion;
        j["agent_id"] = agentId;
        j["op"] = op;
        j["path"] = path;
        j["content_sha256"] = contentSha256;
        j["tier"] = tierName(tier);
        j["prev_hash"] = prevHash;
        j["entry_hash"] = entryHash;
        return j;
    }

    static bool tryFromJson(const ref JSONValue j, out EventEntry e, out string err)
    {
        if (j.type != JSONType.object)
        {
            err = "Event line is not a JSON object.";
            return false;
        }
        e.seq = jsonGetUlong(j, "seq");
        e.eventId = jsonGetStr(j, "event_id");
        e.timestamp = jsonGetStr(j, "timestamp");
        e.overlay = jsonGetStr(j, "overlay");
        e.snapshotVersion = jsonGetUlong(j, "snapshot_version");
        e.agentId = jsonGetStr(j, "agent_id");
        e.op = jsonGetStr(j, "op");
        e.path = jsonGetStr(j, "path");
        e.contentSha256 = jsonGetStr(j, "content_sha256");
        DurabilityTier parsedTier;
        auto tierStr = jsonGetStr(j, "tier");
        if (!parseDurabilityTier(tierStr, parsedTier))
        {
            err = "Invalid durability tier '" ~ tierStr ~ "' on seq " ~ e.seq.to!string;
            return false;
        }
        e.tier = parsedTier;
        e.prevHash = jsonGetStr(j, "prev_hash");
        e.entryHash = jsonGetStr(j, "entry_hash");
        return true;
    }
}

private string encodeField(string v) pure @safe
{
    return v.length.to!string ~ ":" ~ v ~ ";";
}

/// Deterministic length-prefixed SHA-256 chain hash over all immutable fields except `entryHash`.
string computeEntryHash(const ref EventEntry e) pure @safe
{
    string canonical =
        encodeField(e.seq.to!string) ~
        encodeField(e.eventId) ~
        encodeField(e.timestamp) ~
        encodeField(e.overlay) ~
        encodeField(e.snapshotVersion.to!string) ~
        encodeField(e.agentId) ~
        encodeField(e.op) ~
        encodeField(e.path) ~
        encodeField(e.contentSha256) ~
        encodeField(tierName(e.tier)) ~
        encodeField(e.prevHash);
    return sha256HexStr(canonical);
}

/// Expected file digest extracted from the event log for a given `(overlay, path)`.
struct LoggedPathExpectation
{
    string overlay;
    string path;
    string contentSha256;
    ulong snapshotVersion;
    string op;
    string eventId;
    DurabilityTier tier;
}

/// Full verification report produced by `verify-log`.
struct LogVerifyResult
{
    bool ok;
    size_t entryCount;
    string headHash;
    string[] errors;
    AlignmentIssue[] alignmentIssues;
    size_t ephemeralCount;
    size_t journaledCount;
    size_t flushedCount;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["ok"] = ok;
        j["entry_count"] = entryCount;
        j["head_hash"] = headHash;
        JSONValue errs = JSONValue.emptyArray;
        foreach (er; errors)
            errs.array ~= JSONValue(er);
        j["errors"] = errs;
        JSONValue al = JSONValue.emptyArray;
        foreach (ai; alignmentIssues)
            al.array ~= ai.toJson();
        j["alignment_issues"] = al;
        JSONValue tiers = JSONValue.emptyObject;
        tiers["ephemeral_ram"] = ephemeralCount;
        tiers["hash_and_chat_journal"] = journaledCount;
        tiers["flushed_snapshot"] = flushedCount;
        j["tier_counts"] = tiers;
        return j;
    }
}

/// Append-only hash-chained JSONL event log with explicit durability tiers.
final class EventLog
{
    string logPath; // empty for pure-RAM mode (e.g., benchmark hot path)
    EventEntry[] entries;
    string[] loadErrors;

    this(string logPath = "")
    {
        this.logPath = logPath;
    }

    /// Return current chain head hash (or GENESIS_HASH when empty).
    string headHash() const pure nothrow @nogc @safe
    {
        return entries.length > 0 ? entries[$ - 1].entryHash : GENESIS_HASH;
    }

    /// Append a new hash-chained event. When `persist` is true and `logPath` is set,
    /// appends a single JSONL line immediately.
    EventEntry append(string overlay, ulong snapshotVersion, string agentId,
                      string op, string path, string contentSha256,
                      DurabilityTier tier, bool persist = true)
    {
        EventEntry e;
        e.seq = entries.length + 1;
        e.timestamp = utcTimestamp();
        e.overlay = overlay;
        e.snapshotVersion = snapshotVersion;
        e.agentId = agentId;
        e.op = op;
        e.path = path;
        e.contentSha256 = contentSha256;
        e.tier = tier;
        e.prevHash = headHash();
        auto seed = e.seq.to!string ~ ":" ~ overlay ~ ":" ~ snapshotVersion.to!string ~ ":" ~ op ~ ":" ~ path ~ ":" ~ e.prevHash;
        e.eventId = "evt-" ~ formatSeq(e.seq) ~ "-" ~ sha256HexStr(seed)[0 .. 8];
        e.entryHash = computeEntryHash(e);
        entries ~= e;

        if (persist && logPath.length > 0)
        {
            auto parent = dirName(logPath);
            if (parent.length > 0 && !exists(parent))
                mkdirRecurse(parent);
            auto f = File(logPath, "ab");
            scope (exit) f.close();
            f.rawWrite(cast(const(ubyte)[]) (e.toJson().toString() ~ "\n"));
            f.flush();
        }
        return e;
    }

    private static string formatSeq(ulong seq) pure @safe
    {
        auto s = seq.to!string;
        if (s.length >= 6)
            return s;
        return "000000"[0 .. 6 - s.length] ~ s;
    }

    /// Load an existing JSONL event log strictly, capturing malformed lines as errors
    /// instead of silently discarding corrupted records.
    static EventLog load(string path)
    {
        auto log = new EventLog(path);
        if (!exists(path))
            return log;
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
                EventEntry e;
                string err;
                if (!EventEntry.tryFromJson(j, e, err))
                {
                    log.loadErrors ~= "Line " ~ lineNo.to!string ~ ": " ~ err;
                    continue;
                }
                log.entries ~= e;
            }
            catch (JSONException ex)
            {
                log.loadErrors ~= "Line " ~ lineNo.to!string ~ ": invalid JSON (" ~ ex.msg ~ ")";
            }
        }
        return log;
    }

    /// Collect the latest expected digest per path for `overlay` from file-mutation events.
    LoggedPathExpectation[string] expectedPathsForOverlay(string overlayName) const
    {
        LoggedPathExpectation[string] map;
        foreach (ref e; entries)
        {
            if (e.overlay != overlayName)
                continue;
            if (e.op == "overlay_drop")
            {
                map.clear();
                continue;
            }
            if (e.path.length == 0)
                continue;
            if (e.op == "create" || e.op == "modify" || e.op == "delete"
                || e.op == "merge_create" || e.op == "merge_modify" || e.op == "merge_delete")
            {
                string normOp = e.op;
                if (normOp == "merge_create") normOp = "create";
                else if (normOp == "merge_modify") normOp = "modify";
                else if (normOp == "merge_delete") normOp = "delete";
                map[e.path] = LoggedPathExpectation(
                    e.overlay, e.path, e.contentSha256, e.snapshotVersion, normOp, e.eventId, e.tier
                );
            }
        }
        return map;
    }

    /// Verify chain continuity, hashes, seq ordering, monotonicity, tier sanity,
    /// and optionally cross-check live VFS overlays and Vgraph nodes.
    LogVerifyResult verify(const OverlayState[string] vfsOverlays = null,
                           const VgraphEngine graph = null,
                           string overlayFilter = "") const
    {
        LogVerifyResult res;
        res.entryCount = entries.length;
        res.headHash = headHash();
        foreach (er; loadErrors)
            res.errors ~= er;

        string expectedPrev = GENESIS_HASH;
        ulong expectedSeq = 1;
        ulong[string] lastOverlayVersion;
        bool[string] seenEventId;

        foreach (idx, ref e; entries)
        {
            final switch (e.tier)
            {
                case DurabilityTier.ephemeral_ram:         ++res.ephemeralCount; break;
                case DurabilityTier.hash_and_chat_journal: ++res.journaledCount; break;
                case DurabilityTier.flushed_snapshot:      ++res.flushedCount;   break;
            }

            if (e.seq != expectedSeq)
            {
                res.errors ~= "Seq discontinuity at index " ~ idx.to!string
                    ~ ": expected " ~ expectedSeq.to!string ~ ", got " ~ e.seq.to!string;
            }
            expectedSeq = e.seq + 1;

            if (e.eventId.length == 0)
                res.errors ~= "Empty event_id at seq " ~ e.seq.to!string;
            else if ((e.eventId in seenEventId) !is null)
                res.errors ~= "Duplicate event_id '" ~ e.eventId ~ "' at seq " ~ e.seq.to!string;
            else
                seenEventId[e.eventId] = true;

            if (e.prevHash != expectedPrev)
            {
                res.errors ~= "Broken hash chain at seq " ~ e.seq.to!string
                    ~ ": expected prev_hash " ~ expectedPrev ~ ", got " ~ e.prevHash;
            }

            auto recomputed = computeEntryHash(e);
            if (e.entryHash != recomputed)
            {
                res.errors ~= "Tamper/bit-rot detected at seq " ~ e.seq.to!string
                    ~ " (event " ~ e.eventId ~ "): expected entry_hash " ~ recomputed
                    ~ ", got " ~ e.entryHash;
            }
            expectedPrev = e.entryHash;

            if (e.contentSha256.length > 0 && !isValidHexSha256(e.contentSha256))
            {
                res.errors ~= "Malformed content_sha256 at seq " ~ e.seq.to!string
                    ~ ": '" ~ e.contentSha256 ~ "'";
            }

            if ((e.op == "flush" || e.op == "flush_async") && e.tier != DurabilityTier.flushed_snapshot)
            {
                res.errors ~= "Durability tier violation at seq " ~ e.seq.to!string
                    ~ ": flush event must use tier 'flushed_snapshot', got '" ~ tierName(e.tier) ~ "'";
            }

            if (e.overlay.length > 0 && e.op != "overlay_drop" && e.op != "stale_reject")
            {
                if (auto pPrevVer = e.overlay in lastOverlayVersion)
                {
                    if (e.snapshotVersion < *pPrevVer)
                    {
                        res.errors ~= "Out-of-order snapshot_version replay on overlay '" ~ e.overlay
                            ~ "' at seq " ~ e.seq.to!string ~ ": v" ~ e.snapshotVersion.to!string
                            ~ " < previous v" ~ (*pPrevVer).to!string;
                    }
                }
                if (e.snapshotVersion > (lastOverlayVersion.get(e.overlay, 0UL)))
                    lastOverlayVersion[e.overlay] = e.snapshotVersion;
            }
            else if (e.op == "overlay_drop")
            {
                lastOverlayVersion.remove(e.overlay);
            }
        }

        // Cross-check VFS <-> Vgraph <-> EventLog digest alignment when supplied.
        if (vfsOverlays !is null)
        {
            string[] names = vfsOverlays.keys;
            sort(names);
            foreach (ovName; names)
            {
                if (overlayFilter.length > 0 && ovName != overlayFilter)
                    continue;
                auto ov = vfsOverlays[ovName];

                if (graph !is null && (ovName in graph.snapshots) !is null)
                {
                    auto issues = graph.checkAlignment(ovName, ov.entries);
                    res.alignmentIssues ~= issues;
                }

                // Compare latest event-log file digests with live VFS overlay entries.
                auto expected = expectedPathsForOverlay(ovName);
                foreach (relPath, ref exp; expected)
                {
                    auto pEnt = relPath in ov.entries;
                    if (pEnt is null)
                    {
                        if (exp.op != "delete")
                        {
                            res.alignmentIssues ~= AlignmentIssue("vfs_log_missing", ovName, relPath,
                                "file:" ~ relPath, "", exp.contentSha256, 0, exp.snapshotVersion,
                                "Event log expects path in VFS overlay, but VFS entry is missing.");
                        }
                        continue;
                    }
                    const actualDigest = pEnt.deleted ? "" : pEnt.contentSha256;
                    if (actualDigest != exp.contentSha256)
                    {
                        res.alignmentIssues ~= AlignmentIssue("vfs_log_digest_mismatch", ovName, relPath,
                            "file:" ~ relPath, actualDigest, exp.contentSha256,
                            pEnt.version_, exp.snapshotVersion,
                            "VFS content_sha256 disagrees with latest hash-chained event log entry.");
                    }
                }
            }
        }

        res.ok = (res.errors.length == 0 && res.alignmentIssues.length == 0);
        return res;
    }
}
