module vgraph.types;

import std.algorithm.searching : canFind, startsWith;
import std.conv : to;
import std.datetime.systime : Clock;
import std.datetime.timezone : UTC;
import std.digest.sha : LetterCase, sha256Of, toHexString;
import std.exception : enforce;
import std.file : exists, mkdirRecurse, read, remove, rename;
import std.json : JSONType, JSONValue;
import std.path : buildNormalizedPath, dirName, isAbsolute;
import std.process : environment, thisProcessID;
import std.stdio : File;
import std.string : indexOf, replace, split, strip, toLower;

/// Canonical empty-file SHA-256 digest (hex, lowercase).
enum string EMPTY_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

/// Genesis hash for the first entry of a hash-chained event log (64 zeros).
enum string GENESIS_HASH = "0000000000000000000000000000000000000000000000000000000000000000";

/// Conversion schema identifier emitted on flush.
enum string CONVERSION_SCHEMA_VERSION = "vgraph.conversion.v1";

/// Maximum byte length allowed in a single Vgraph node attribute value.
/// Prevents giant file blobs from leaking into graph metadata nodes.
enum size_t MAX_GRAPH_ATTR_BYTES = 4096;

/// Durability tiers ordered from lowest to highest durability.
enum DurabilityTier : ubyte
{
    ephemeral_ram = 0,
    hash_and_chat_journal = 1,
    flushed_snapshot = 2
}

/// File operation inside an overlay.
enum OverlayOp : ubyte
{
    create = 0,
    modify = 1,
    delete_ = 2
}

/// Per-version agent sign-off decision.
enum SignoffStatus : ubyte
{
    approved = 0,
    rejected = 1
}

/// Exception thrown for vgraph validation, gating, or integrity failures.
class VgraphException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure @safe nothrow
    {
        super(msg, file, line);
    }
}

/// Pure @nogc durability tier label.
string tierName(DurabilityTier tier) pure nothrow @nogc @safe
{
    final switch (tier)
    {
        case DurabilityTier.ephemeral_ram:
            return "ephemeral_ram";
        case DurabilityTier.hash_and_chat_journal:
            return "hash_and_chat_journal";
        case DurabilityTier.flushed_snapshot:
            return "flushed_snapshot";
    }
}

/// Pure @nogc numeric rank for durability comparisons.
ubyte tierRank(DurabilityTier tier) pure nothrow @nogc @safe
{
    return cast(ubyte) tier;
}

/// Pure @nogc parser for durability tier strings.
bool parseDurabilityTier(scope const(char)[] s, out DurabilityTier tier) pure nothrow @nogc @safe
{
    if (s == "ephemeral_ram")
    {
        tier = DurabilityTier.ephemeral_ram;
        return true;
    }
    if (s == "hash_and_chat_journal")
    {
        tier = DurabilityTier.hash_and_chat_journal;
        return true;
    }
    if (s == "flushed_snapshot")
    {
        tier = DurabilityTier.flushed_snapshot;
        return true;
    }
    return false;
}

/// Pure @nogc overlay operation label.
string overlayOpName(OverlayOp op) pure nothrow @nogc @safe
{
    final switch (op)
    {
        case OverlayOp.create:
            return "create";
        case OverlayOp.modify:
            return "modify";
        case OverlayOp.delete_:
            return "delete";
    }
}

/// Pure @nogc parser for overlay operations.
bool parseOverlayOp(scope const(char)[] s, out OverlayOp op) pure nothrow @nogc @safe
{
    if (s == "create")
    {
        op = OverlayOp.create;
        return true;
    }
    if (s == "modify")
    {
        op = OverlayOp.modify;
        return true;
    }
    if (s == "delete")
    {
        op = OverlayOp.delete_;
        return true;
    }
    return false;
}

/// Pure @nogc sign-off status label.
string signoffStatusName(SignoffStatus status) pure nothrow @nogc @safe
{
    final switch (status)
    {
        case SignoffStatus.approved:
            return "approved";
        case SignoffStatus.rejected:
            return "rejected";
    }
}

/// Pure @nogc parser for sign-off status strings.
bool parseSignoffStatus(scope const(char)[] s, out SignoffStatus status) pure nothrow @nogc @safe
{
    if (s == "approved")
    {
        status = SignoffStatus.approved;
        return true;
    }
    if (s == "rejected")
    {
        status = SignoffStatus.rejected;
        return true;
    }
    return false;
}

/// Pure @nogc validation for lowercase 64-char hex SHA-256 digests.
bool isValidHexSha256(scope const(char)[] s) pure nothrow @nogc @safe
{
    if (s.length != 64)
        return false;
    foreach (c; s)
    {
        const bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        if (!ok)
            return false;
    }
    return true;
}

/// Pure @nogc check for characters forbidden in normalized relative paths.
bool isForbiddenRelPathChar(char c) pure nothrow @nogc @safe
{
    return c == '\0' || c == '\r' || c == '\n' || c == ':';
}

/// Pure @nogc decision: should a flush be blocked by sign-off policy?
bool signoffBlocksFlush(bool requireSignoff, bool force, bool approved, bool rejected) pure nothrow @nogc @safe
{
    if (force)
        return false;
    if (!requireSignoff)
        return false;
    if (rejected)
        return true;
    return !approved;
}

/// Pure @nogc version gate: returns true if candidateVersion is stale relative
/// to already-flushed or current RAM versions.
bool isStaleVersion(ulong candidateVersion, ulong highestFlushedVersion, ulong currentRamVersion) pure nothrow @nogc @safe
{
    if (candidateVersion < currentRamVersion)
        return true;
    if (highestFlushedVersion > 0 && candidateVersion <= highestFlushedVersion)
        return true;
    return false;
}

/// Pure @nogc check for safe overlay/agent identifiers.
bool isValidName(scope const(char)[] name) pure nothrow @nogc @safe
{
    if (name.length == 0 || name.length > 96)
        return false;
    foreach (c; name)
    {
        const bool ok = (c >= 'a' && c <= 'z')
            || (c >= 'A' && c <= 'Z')
            || (c >= '0' && c <= '9')
            || c == '-' || c == '_' || c == '.';
        if (!ok)
            return false;
    }
    if (name == "." || name == "..")
        return false;
    return true;
}

/// Compute lowercase hex SHA-256 digest of a byte slice.
string sha256Hex(const(ubyte)[] data) pure @safe
{
    auto digest = sha256Of(data);
    return toHexString!(LetterCase.lower)(digest).idup;
}

/// Compute lowercase hex SHA-256 digest of a UTF-8 string.
string sha256HexStr(string text) pure @safe
{
    return sha256Hex(cast(const(ubyte)[]) text);
}

/// Return current UTC ISO-8601 timestamp string.
string utcTimestamp()
{
    return Clock.currTime(UTC()).toISOExtString();
}

/// Normalize and validate a repo-relative path using forward slashes.
/// Rejects absolute paths, drive letters, parent traversal, NUL/newlines, and `.git`.
string normalizeRelPath(string raw)
{
    string s = raw.strip().replace("\\", "/");
    enforce!VgraphException(s.length > 0, "Relative path cannot be empty.");
    foreach (c; s)
        enforce!VgraphException(!isForbiddenRelPathChar(c),
            "Relative path contains forbidden character: " ~ raw);
    enforce!VgraphException(!s.startsWith("/"), "Path must be repo-relative, not absolute: " ~ raw);

    // Strip leading ./ sequences and collapse duplicate slashes.
    while (s.startsWith("./"))
        s = s[2 .. $];

    string[] parts;
    foreach (seg; s.split("/"))
    {
        if (seg.length == 0 || seg == ".")
            continue;
        enforce!VgraphException(seg != "..", "Path traversal ('..') is not allowed: " ~ raw);
        parts ~= seg;
    }
    enforce!VgraphException(parts.length > 0, "Relative path resolves to empty: " ~ raw);
    enforce!VgraphException(parts[0].toLower() != ".git",
        "Overlay edits cannot target '.git' internals: " ~ raw);

    string result = parts[0];
    foreach (p; parts[1 .. $])
        result ~= "/" ~ p;
    return result;
}

/// Normalize a filesystem directory path for display and hashing.
string normalizeAbsDir(string raw)
{
    return buildNormalizedPath(raw);
}

/// Compute the default external state directory for a target repository root.
/// Intentionally placed outside the repo tree to guarantee zero working-tree pollution.
string defaultStateDir(string repoRoot)
{
    auto norm = normalizeAbsDir(repoRoot);
    version (Windows)
    {
        auto hashKey = sha256HexStr(norm.toLower())[0 .. 16];
        auto localApp = environment.get("LOCALAPPDATA", "");
        if (localApp.length > 0)
            return buildNormalizedPath(localApp, "vgraph", "workspaces", hashKey);
        auto userProfile = environment.get("USERPROFILE", ".");
        return buildNormalizedPath(userProfile, ".vgraph", "workspaces", hashKey);
    }
    else
    {
        auto hashKey = sha256HexStr(norm)[0 .. 16];
        auto xdg = environment.get("XDG_STATE_HOME", "");
        if (xdg.length > 0)
            return buildNormalizedPath(xdg, "vgraph", "workspaces", hashKey);
        auto home = environment.get("HOME", ".");
        return buildNormalizedPath(home, ".local", "state", "vgraph", "workspaces", hashKey);
    }
}

/// Check whether bytes look like valid UTF-8 text without NUL bytes.
bool isLikelyUtf8Text(const(ubyte)[] data) pure @safe
{
    import std.utf : validate, UTFException;

    foreach (b; data)
        if (b == 0)
            return false;
    try
    {
        validate(cast(const(char)[]) data);
        return true;
    }
    catch (UTFException)
    {
        return false;
    }
}

/// Read all raw bytes from a file path.
ubyte[] readAllBytes(string path)
{
    return cast(ubyte[]) read(path);
}

/// Read a UTF-8 file as a string (stripping UTF-8 BOM only if explicitly absent — preserves exact bytes).
string readTextUtf8(string path)
{
    auto raw = readAllBytes(path);
    return cast(string) raw.idup;
}

/// Monotonic per-process temp sequence for atomic write names.
private shared ulong gTmpSeq = 0;

/// Best-effort file removal helper usable inside `scope(exit)`.
void removeQuietly(string path) nothrow
{
    try
    {
        if (exists(path))
            remove(path);
    }
    catch (Exception) {}
}

/// Best-effort recursive directory removal helper usable inside `scope(exit)`.
void rmdirQuietly(string path) nothrow
{
    import std.file : rmdirRecurse;
    try
    {
        if (exists(path))
            rmdirRecurse(path);
    }
    catch (Exception) {}
}

/// Atomically write bytes to targetPath using a sibling temp file, optional OS fsync,
/// and atomic rename/replace. Cleans up temp files on failure.
void atomicWriteFile(string targetPath, const(ubyte)[] data, bool doFsync = true)
{
    import core.atomic : atomicOp;

    auto parent = dirName(targetPath);
    if (parent.length > 0 && !exists(parent))
        mkdirRecurse(parent);

    auto seq = atomicOp!"+="(gTmpSeq, 1UL);
    auto tmpPath = targetPath ~ ".vgraph-tmp-" ~ thisProcessID.to!string ~ "-" ~ seq.to!string;
    bool committed = false;
    scope (exit)
    {
        if (!committed && exists(tmpPath))
            removeQuietly(tmpPath);
    }

    {
        auto f = File(tmpPath, "wb");
        scope (exit) f.close();
        if (data.length > 0)
            f.rawWrite(data);
        f.flush();
        if (doFsync)
            f.sync();
    }

    version (Windows)
    {
        import core.sys.windows.winbase : MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH;
        import core.sys.windows.winbase : GetLastError;
        import std.utf : toUTF16z;

        const flags = MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH;
        if (!MoveFileExW(tmpPath.toUTF16z, targetPath.toUTF16z, flags))
        {
            throw new VgraphException("atomicWriteFile MoveFileExW failed for '" ~ targetPath
                ~ "' (err=" ~ GetLastError().to!string ~ ")");
        }
    }
    else
    {
        rename(tmpPath, targetPath);
    }
    committed = true;
}

/// Atomically write UTF-8 text (no BOM) to targetPath.
void atomicWriteText(string targetPath, string text, bool doFsync = true)
{
    atomicWriteFile(targetPath, cast(const(ubyte)[]) text, doFsync);
}

/// Safe JSON field lookup helpers.
bool jsonHasKey(const ref JSONValue obj, string key)
{
    return obj.type == JSONType.object && (key in obj.object) !is null;
}

string jsonGetStr(const ref JSONValue obj, string key, string fallback = "")
{
    if (!jsonHasKey(obj, key))
        return fallback;
    auto v = obj.object[key];
    return v.type == JSONType.string ? v.str : fallback;
}

ulong jsonGetUlong(const ref JSONValue obj, string key, ulong fallback = 0)
{
    if (!jsonHasKey(obj, key))
        return fallback;
    auto v = obj.object[key];
    if (v.type == JSONType.uinteger)
        return v.uinteger;
    if (v.type == JSONType.integer && v.integer >= 0)
        return cast(ulong) v.integer;
    return fallback;
}

bool jsonGetBool(const ref JSONValue obj, string key, bool fallback = false)
{
    if (!jsonHasKey(obj, key))
        return fallback;
    auto v = obj.object[key];
    if (v.type == JSONType.true_)
        return true;
    if (v.type == JSONType.false_)
        return false;
    return fallback;
}
