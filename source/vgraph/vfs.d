module vgraph.vfs;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import std.algorithm.sorting : sort;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, isFile, mkdirRecurse, remove;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import tgc.region : Region;
import vgraph.types;

/// Content-addressed in-memory blob store keyed by lowercase SHA-256 hex.
/// Kept strictly separate from graph/metadata nodes so large payloads never
/// bloat relationship traversals or graph serialization.
final class BlobStore
{
    private ubyte[][string] _blobs;
    private size_t _uniqueBytes = 0;
    private size_t _logicalWrites = 0;
    private size_t _dedupHits = 0;

    /// Store raw bytes and return their SHA-256 hex digest.
    /// Identical content reuses the existing RAM allocation (dedup).
    string put(const(ubyte)[] data)
    {
        ++_logicalWrites;
        auto digest = sha256Hex(data);
        if (auto existing = digest in _blobs)
        {
            ++_dedupHits;
            return digest;
        }
        auto copy = data.dup;
        _blobs[digest] = copy;
        _uniqueBytes += copy.length;
        return digest;
    }

    /// Store bytes with an already-verified digest (used during state load).
    void putVerified(string digest, const(ubyte)[] data)
    {
        enforce!VgraphException(isValidHexSha256(digest), "Invalid SHA-256 digest: " ~ digest);
        auto actual = sha256Hex(data);
        enforce!VgraphException(actual == digest,
            "Blob integrity error: expected " ~ digest ~ ", got " ~ actual);
        if ((digest in _blobs) is null)
        {
            auto copy = data.dup;
            _blobs[digest] = copy;
            _uniqueBytes += copy.length;
        }
    }

    /// Return true when a blob with this digest is cached in RAM.
    bool has(string digest) const nothrow @nogc
    {
        return (digest in _blobs) !is null;
    }

    /// Retrieve cached bytes by digest, or throw if absent.
    const(ubyte)[] get(string digest) const
    {
        auto p = digest in _blobs;
        enforce!VgraphException(p !is null, "Blob not found in RAM store: " ~ digest);
        return *p;
    }

    /// Retrieve cached bytes or null if missing.
    const(ubyte)[] tryGet(string digest) const nothrow @nogc
    {
        auto p = digest in _blobs;
        return p !is null ? *p : null;
    }

    size_t blobCount() const pure nothrow @nogc { return _blobs.length; }
    size_t totalUniqueBytes() const pure nothrow @nogc { return _uniqueBytes; }
    size_t logicalWrites() const pure nothrow @nogc { return _logicalWrites; }
    size_t dedupHits() const pure nothrow @nogc { return _dedupHits; }

    /// Persist missing blobs to `<stateDir>/blobs/<sha256>` (outside repo root).
    size_t persistToDir(string blobsDir) const
    {
        if (!exists(blobsDir))
            mkdirRecurse(blobsDir);
        size_t written = 0;
        foreach (digest, data; _blobs)
        {
            auto path = buildPath(blobsDir, digest);
            if (!exists(path))
            {
                atomicWriteFile(path, data, false);
                ++written;
            }
        }
        return written;
    }

    /// Load a single blob lazily from `<stateDir>/blobs/<sha256>` if present.
    bool loadOneFromDir(string blobsDir, string digest)
    {
        if (has(digest))
            return true;
        if (!isValidHexSha256(digest))
            return false;
        auto path = buildPath(blobsDir, digest);
        if (!exists(path) || !isFile(path))
            return false;
        auto data = readAllBytes(path);
        putVerified(digest, data);
        return true;
    }

    /// Clear in-memory blobs (e.g., to simulate volatile RAM loss in tests).
    void clear()
    {
        _blobs.clear();
        _uniqueBytes = 0;
    }
}

/// Explicit per-version agent sign-off entry.
struct SignoffRecord
{
    string agentId;
    ulong snapshotVersion;
    SignoffStatus status;
    string note;
    string timestamp;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["agent_id"] = agentId;
        j["snapshot_version"] = snapshotVersion;
        j["status"] = signoffStatusName(status);
        j["note"] = note;
        j["timestamp"] = timestamp;
        return j;
    }

    static SignoffRecord fromJson(const ref JSONValue j)
    {
        SignoffRecord r;
        r.agentId = jsonGetStr(j, "agent_id");
        r.snapshotVersion = jsonGetUlong(j, "snapshot_version");
        SignoffStatus st;
        enforce!VgraphException(parseSignoffStatus(jsonGetStr(j, "status"), st),
            "Invalid sign-off status in state JSON.");
        r.status = st;
        r.note = jsonGetStr(j, "note");
        r.timestamp = jsonGetStr(j, "timestamp");
        return r;
    }
}

/// Metadata entry for a single overlay path. Never holds raw file bytes.
struct VfsEntry
{
    string relPath;
    string contentSha256; // empty when deleted tombstone
    string baseSha256;    // digest on disk at first touch (empty if absent)
    size_t sizeBytes;
    bool deleted;
    bool dirty;
    ulong version_;
    string lastAgentId;
    OverlayOp op;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["rel_path"] = relPath;
        j["content_sha256"] = contentSha256;
        j["base_sha256"] = baseSha256;
        j["size_bytes"] = sizeBytes;
        j["deleted"] = deleted;
        j["dirty"] = dirty;
        j["version"] = version_;
        j["last_agent_id"] = lastAgentId;
        j["op"] = overlayOpName(op);
        return j;
    }

    static VfsEntry fromJson(const ref JSONValue j)
    {
        VfsEntry e;
        e.relPath = normalizeRelPath(jsonGetStr(j, "rel_path"));
        e.contentSha256 = jsonGetStr(j, "content_sha256");
        e.baseSha256 = jsonGetStr(j, "base_sha256");
        e.sizeBytes = cast(size_t) jsonGetUlong(j, "size_bytes");
        e.deleted = jsonGetBool(j, "deleted");
        e.dirty = jsonGetBool(j, "dirty");
        e.version_ = jsonGetUlong(j, "version");
        e.lastAgentId = jsonGetStr(j, "last_agent_id");
        OverlayOp parsed;
        if (!parseOverlayOp(jsonGetStr(j, "op"), parsed))
            parsed = e.deleted ? OverlayOp.delete_ : OverlayOp.modify;
        e.op = parsed;
        return e;
    }
}

/// One materialized file change inside a conversion schema.
struct ConversionPlanItem
{
    string relPath;
    OverlayOp op;
    string contentSha256;
    string baseSha256;
    size_t sizeBytes;
    ulong version_;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["rel_path"] = relPath;
        j["op"] = overlayOpName(op);
        j["content_sha256"] = contentSha256;
        j["base_sha256"] = baseSha256;
        j["size_bytes"] = sizeBytes;
        j["version"] = version_;
        return j;
    }
}

/// Conversion schema materialized when flushing RAM overlay state back to disk.
struct ConversionSchema
{
    string schemaVersion = CONVERSION_SCHEMA_VERSION;
    string overlayName;
    string targetRepoRoot;
    ulong snapshotVersion;
    string[] approvedBy;
    bool forced;
    ConversionPlanItem[] items;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["schema_version"] = schemaVersion;
        j["overlay"] = overlayName;
        j["target_repo_root"] = targetRepoRoot;
        j["snapshot_version"] = snapshotVersion;
        JSONValue appr = JSONValue.emptyArray;
        foreach (a; approvedBy)
            appr.array ~= JSONValue(a);
        j["approved_by"] = appr;
        j["forced"] = forced;
        JSONValue arr = JSONValue.emptyArray;
        foreach (it; items)
            arr.array ~= it.toJson();
        j["items"] = arr;
        return j;
    }
}

/// Mutable overlay snapshot state with dirty flags, versions, and sign-offs.
final class OverlayState
{
    string name;
    string parentName; // "" for base, otherwise source overlay name
    ulong baseVersion;
    ulong currentVersion;
    ulong flushedVersion;
    VfsEntry[string] entries;
    SignoffRecord[] signoffs;
    string createdAt;
    string updatedAt;

    this(string name, string parentName = "", ulong baseVersion = 0)
    {
        this.name = name;
        this.parentName = parentName;
        this.baseVersion = baseVersion;
        this.currentVersion = baseVersion;
        this.flushedVersion = 0;
        auto now = utcTimestamp();
        this.createdAt = now;
        this.updatedAt = now;
    }

    size_t dirtyCount() const pure nothrow @nogc
    {
        size_t n = 0;
        foreach (ref e; entries.byValue)
            if (e.dirty)
                ++n;
        return n;
    }

    VfsEntry[] sortedEntries(bool dirtyOnly = false) const
    {
        string[] keys;
        keys.reserve(entries.length);
        foreach (k, ref e; entries)
        {
            if (!dirtyOnly || e.dirty)
                keys ~= k;
        }
        sort(keys);
        VfsEntry[] result;
        result.reserve(keys.length);
        foreach (k; keys)
            result ~= entries[k];
        return result;
    }

    /// Return whether version has at least one approval and zero rejections.
    void signoffStatusForVersion(ulong ver, out bool approved, out bool rejected, out string[] approvers) const
    {
        approved = false;
        rejected = false;
        approvers = null;
        foreach (ref s; signoffs)
        {
            if (s.snapshotVersion != ver)
                continue;
            if (s.status == SignoffStatus.rejected)
                rejected = true;
            else if (s.status == SignoffStatus.approved)
            {
                approved = true;
                approvers ~= s.agentId;
            }
        }
    }

    bool isApprovedForVersion(ulong ver) const
    {
        bool approved, rejected;
        string[] approvers;
        signoffStatusForVersion(ver, approved, rejected, approvers);
        return approved && !rejected;
    }

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["name"] = name;
        j["parent_name"] = parentName;
        j["base_version"] = baseVersion;
        j["current_version"] = currentVersion;
        j["flushed_version"] = flushedVersion;
        j["created_at"] = createdAt;
        j["updated_at"] = updatedAt;

        JSONValue eArr = JSONValue.emptyArray;
        foreach (e; sortedEntries(false))
            eArr.array ~= e.toJson();
        j["entries"] = eArr;

        JSONValue sArr = JSONValue.emptyArray;
        foreach (s; signoffs)
            sArr.array ~= s.toJson();
        j["signoffs"] = sArr;
        return j;
    }

    static OverlayState fromJson(const ref JSONValue j)
    {
        auto ov = new OverlayState(
            jsonGetStr(j, "name"),
            jsonGetStr(j, "parent_name"),
            jsonGetUlong(j, "base_version")
        );
        ov.currentVersion = jsonGetUlong(j, "current_version");
        ov.flushedVersion = jsonGetUlong(j, "flushed_version");
        ov.createdAt = jsonGetStr(j, "created_at");
        ov.updatedAt = jsonGetStr(j, "updated_at");
        if (jsonHasKey(j, "entries") && j.object["entries"].type == JSONType.array)
        {
            foreach (item; j.object["entries"].array)
            {
                auto e = VfsEntry.fromJson(item);
                ov.entries[e.relPath] = e;
            }
        }
        if (jsonHasKey(j, "signoffs") && j.object["signoffs"].type == JSONType.array)
        {
            foreach (item; j.object["signoffs"].array)
                ov.signoffs ~= SignoffRecord.fromJson(item);
        }
        return ov;
    }
}

/// Result returned from a single RAM VFS edit or delete.
struct EditResult
{
    string overlay;
    string relPath;
    OverlayOp op;
    ulong snapshotVersion;
    string baseSha256;
    string prevSha256;
    string newSha256;
    bool prevExists;
    bool prevIsText;
    bool newIsText;
    string prevText;
    string newText;
    size_t sizeBytes;
    bool dedupHit;
    string agentId;
}

/// Result of flushing an overlay to disk.
struct FlushResult
{
    ConversionSchema schema;
    size_t writtenFiles;
    size_t deletedFiles;
    size_t fsyncCalls;
    size_t staleRejected;
    bool asyncMode;
    DurabilityTier tier = DurabilityTier.flushed_snapshot;
    string timestamp;
}

/// Single path entry sent to the version-gated async background writer.
struct AsyncWriteTask
{
    string overlay;
    string relPath;
    string targetPath;
    string contentSha256;
    immutable(ubyte)[] data;
    bool deleted;
    ulong snapshotVersion;
    bool doFsync;
    uint preWriteDelayMs;
}

/// Summary counters from the version-gated async writer.
struct AsyncWriterStats
{
    size_t enqueued;
    size_t written;
    size_t deleted;
    size_t fsyncCalls;
    size_t staleRejected;
    string[] rejectedReasons;
}

private struct PathVersionSlot
{
    string key;
    ulong version_;
}

/// Opt-in version-gated asynchronous disk writer backed by a `tgc.Region`.
/// Shared payloads cross threads via the region (every member thread attaches
/// and detaches cleanly), and stale writes whose version lags either the live
/// RAM version or an already-flushed disk version are strictly dropped.
final class VersionGatedAsyncWriter
{
    alias VersionLookupFn = ulong delegate(string overlay, string relPath);

    private Region _region;
    private Mutex _mutex;
    private Condition _cond;
    private Thread _worker;
    private bool _running;
    private bool _stopping;
    private AsyncWriteTask[] _queue;
    private PathVersionSlot[] _highestFlushed;
    private AsyncWriterStats _stats;
    private VersionLookupFn _ramVersionFn;
    private string _lastError;

    this(VersionLookupFn ramVersionFn = null)
    {
        _region = Region.create();
        _region.attach();
        _mutex = new Mutex();
        _cond = new Condition(_mutex);
        _ramVersionFn = ramVersionFn;
    }

    // Note: Do not join worker threads inside a GC class destructor (`~this`).
    // Callers stop the writer deterministically via `stop()`.

    /// Start background writer thread if not already running.
    void start()
    {
        synchronized (_mutex)
        {
            if (_running)
                return;
            _stopping = false;
            _running = true;
            _worker = new Thread(&workerLoop);
            _worker.start();
        }
    }

    /// Stop background writer thread after draining queued work.
    void stop()
    {
        Thread t;
        synchronized (_mutex)
        {
            if (!_running)
                return;
            _stopping = true;
            _cond.notifyAll();
            t = _worker;
        }
        if (t !is null)
            t.join();
        synchronized (_mutex)
        {
            _running = false;
            _worker = null;
        }
    }

    private ulong getHighestFlushedLocked(string key) const pure nothrow @nogc
    {
        foreach (ref s; _highestFlushed)
            if (s.key == key)
                return s.version_;
        return 0;
    }

    private void setHighestFlushedLocked(string key, ulong ver)
    {
        auto rs = _region.enter();
        foreach (ref s; _highestFlushed)
        {
            if (s.key == key)
            {
                if (ver > s.version_)
                    s.version_ = ver;
                return;
            }
        }
        _highestFlushed ~= PathVersionSlot(_region.idup(key), ver);
    }

    private string makeKey(string overlay, string relPath)
    {
        auto rs = _region.enter();
        return _region.idup(overlay ~ "::" ~ relPath);
    }

    /// Seed the flushed version floor for a path (useful in tests/recovery).
    void seedFlushedVersion(string overlay, string relPath, ulong ver)
    {
        _region.attach();
        auto key = makeKey(overlay, relPath);
        synchronized (_mutex)
        {
            setHighestFlushedLocked(key, ver);
        }
    }

    /// Enqueue a write task. Copies payload into the shared `tgc.Region` and
    /// rejects immediately if the task is already stale relative to flushed/RAM state.
    /// Returns true if accepted for background flush, false if dropped as stale.
    bool enqueue(string overlay, string relPath, string targetPath,
                 string contentSha256, const(ubyte)[] data, bool deleted,
                 ulong snapshotVersion, bool doFsync = true, uint preWriteDelayMs = 0)
    {
        _region.attach();
        start();

        auto key = makeKey(overlay, relPath);
        ulong liveVer = snapshotVersion;
        if (_ramVersionFn !is null)
        {
            const queried = _ramVersionFn(overlay, relPath);
            if (queried > liveVer)
                liveVer = queried;
        }

        synchronized (_mutex)
        {
            const flushedVer = getHighestFlushedLocked(key);
            if (isStaleVersion(snapshotVersion, flushedVer, liveVer))
            {
                ++_stats.staleRejected;
                auto rs = _region.enter();
                _stats.rejectedReasons ~= _region.idup(
                    "enqueue stale " ~ overlay ~ ":" ~ relPath
                    ~ " v" ~ snapshotVersion.to!string
                    ~ " (ram=v" ~ liveVer.to!string
                    ~ ", flushed=v" ~ flushedVer.to!string ~ ")"
                );
                return false;
            }

            AsyncWriteTask task;
            {
                auto rs = _region.enter();
                task.overlay = _region.idup(overlay);
                task.relPath = _region.idup(relPath);
                task.targetPath = _region.idup(targetPath);
                task.contentSha256 = _region.idup(contentSha256);
                task.data = data.length > 0 ? _region.idup(data) : null;
                task.deleted = deleted;
                task.snapshotVersion = snapshotVersion;
                task.doFsync = doFsync;
                task.preWriteDelayMs = preWriteDelayMs;
                _queue ~= task;
                ++_stats.enqueued;
            }
            _cond.notify();
        }
        return true;
    }

    /// Block until all currently queued tasks finish processing.
    void waitIdle()
    {
        synchronized (_mutex)
        {
            while (_queue.length > 0 || _activeWork)
                _cond.wait();
        }
    }

    private bool _activeWork = false;

    AsyncWriterStats stats()
    {
        synchronized (_mutex)
        {
            AsyncWriterStats copy;
            copy.enqueued = _stats.enqueued;
            copy.written = _stats.written;
            copy.deleted = _stats.deleted;
            copy.fsyncCalls = _stats.fsyncCalls;
            copy.staleRejected = _stats.staleRejected;
            copy.rejectedReasons = _stats.rejectedReasons.dup;
            return copy;
        }
    }

    string lastError()
    {
        synchronized (_mutex)
        {
            return _lastError;
        }
    }

    private void workerLoop()
    {
        _region.attach();
        scope (exit) _region.detach();

        while (true)
        {
            AsyncWriteTask task;
            synchronized (_mutex)
            {
                while (_queue.length == 0 && !_stopping)
                    _cond.wait();
                if (_queue.length == 0 && _stopping)
                    return;
                task = _queue[0];
                _queue = _queue[1 .. $];
                _activeWork = true;
            }

            try
            {
                if (task.preWriteDelayMs > 0)
                    Thread.sleep(dur!"msecs"(task.preWriteDelayMs));

                auto key = makeKey(task.overlay, task.relPath);
                ulong liveVer = task.snapshotVersion;
                if (_ramVersionFn !is null)
                {
                    const queried = _ramVersionFn(task.overlay, task.relPath);
                    if (queried > liveVer)
                        liveVer = queried;
                }

                bool stale = false;
                ulong flushedVer = 0;
                synchronized (_mutex)
                {
                    flushedVer = getHighestFlushedLocked(key);
                    stale = isStaleVersion(task.snapshotVersion, flushedVer, liveVer);
                    if (stale)
                    {
                        ++_stats.staleRejected;
                        auto rs = _region.enter();
                        _stats.rejectedReasons ~= _region.idup(
                            "worker stale " ~ task.overlay ~ ":" ~ task.relPath
                            ~ " v" ~ task.snapshotVersion.to!string
                            ~ " (ram=v" ~ liveVer.to!string
                            ~ ", flushed=v" ~ flushedVer.to!string ~ ")"
                        );
                    }
                }

                if (!stale)
                {
                    if (task.deleted)
                    {
                        if (exists(task.targetPath) && isFile(task.targetPath))
                            remove(task.targetPath);
                        synchronized (_mutex)
                        {
                            setHighestFlushedLocked(key, task.snapshotVersion);
                            ++_stats.deleted;
                        }
                    }
                    else
                    {
                        atomicWriteFile(task.targetPath, task.data, task.doFsync);
                        synchronized (_mutex)
                        {
                            setHighestFlushedLocked(key, task.snapshotVersion);
                            ++_stats.written;
                            if (task.doFsync)
                                ++_stats.fsyncCalls;
                        }
                    }
                }
            }
            catch (Throwable ex)
            {
                synchronized (_mutex)
                {
                    auto rs = _region.enter();
                    _lastError = _region.idup(ex.msg);
                }
            }

            synchronized (_mutex)
            {
                _activeWork = false;
                if (_queue.length == 0)
                    _cond.notifyAll();
            }
        }
    }
}

/// High-throughput in-RAM worktree VFS with external overlay state, content-addressed
/// blob storage, per-version agent sign-offs, and atomic conversion flush.
final class RamVfs
{
    string repoRoot;
    string stateDir;
    BlobStore blobs;
    OverlayState[string] overlays;
    ulong globalVersion = 0;
    size_t flushCount = 0;
    size_t fsyncCount = 0;
    size_t filesWritten = 0;
    private ulong[string] _flushedFloorByPath; // "overlay::relPath" -> version

    this(string repoRoot, string stateDir = "")
    {
        this.repoRoot = normalizeAbsDir(repoRoot);
        this.stateDir = stateDir.length > 0 ? normalizeAbsDir(stateDir) : defaultStateDir(this.repoRoot);
        this.blobs = new BlobStore();
        this.overlays["base"] = new OverlayState("base", "", 0);
    }

    string blobsDir() const { return buildPath(stateDir, "blobs"); }
    string stateFilePath() const { return buildPath(stateDir, "vfs-state.json"); }

    /// Ensure an overlay exists or throw.
    OverlayState requireOverlay(string name)
    {
        auto p = name in overlays;
        enforce!VgraphException(p !is null, "Overlay not found: " ~ name);
        return *p;
    }

    /// Create a new isolated overlay branched from `parentName` (default `"base"`).
    /// Zero writes are performed inside `repoRoot`.
    OverlayState createOverlay(string name, string parentName = "base")
    {
        enforce!VgraphException(isValidName(name), "Invalid overlay name: " ~ name);
        enforce!VgraphException((name in overlays) is null, "Overlay already exists: " ~ name);
        auto parent = requireOverlay(parentName);
        auto ov = new OverlayState(name, parentName, parent.currentVersion);
        // Copy-on-write snapshot of parent's metadata entries (clean until touched in this overlay).
        foreach (k, ref e; parent.entries)
        {
            VfsEntry copy = e;
            copy.dirty = false;
            ov.entries[k] = copy;
        }
        overlays[name] = ov;
        return ov;
    }

    /// Read the baseline file bytes from target `repoRoot` (read-only).
    private bool readBaseDisk(string normRel, out ubyte[] bytes, out string digest) const
    {
        auto full = buildPath(repoRoot, normRel);
        if (exists(full) && isFile(full))
        {
            bytes = readAllBytes(full);
            digest = sha256Hex(bytes);
            return true;
        }
        bytes = null;
        digest = "";
        return false;
    }

    /// Resolve effective bytes for `relPath` in `overlay` (RAM overlay -> base disk).
    bool resolveBytes(string overlayName, string relPath, out ubyte[] bytes, out string digest)
    {
        auto normRel = normalizeRelPath(relPath);
        auto ov = requireOverlay(overlayName);
        if (auto p = normRel in ov.entries)
        {
            if (p.deleted)
            {
                bytes = null;
                digest = "";
                return false;
            }
            if (!blobs.has(p.contentSha256))
                blobs.loadOneFromDir(blobsDir(), p.contentSha256);
            bytes = blobs.get(p.contentSha256).dup;
            digest = p.contentSha256;
            return true;
        }
        return readBaseDisk(normRel, bytes, digest);
    }

    /// Return the latest known snapshot version for `(overlay, relPath)` in RAM.
    ulong currentPathVersion(string overlayName, string relPath) const
    {
        auto pOv = overlayName in overlays;
        if (pOv is null)
            return 0;
        auto pEnt = relPath in pOv.entries;
        if (pEnt is null)
            return 0;
        return pEnt.version_;
    }

    /// Apply an in-RAM create/modify edit to `overlayName`. Never touches `repoRoot`.
    EditResult editContent(string overlayName, string relPath, const(ubyte)[] content, string agentId = "agent")
    {
        enforce!VgraphException(overlayName != "base", "Cannot edit 'base' directly; create an overlay first.");
        enforce!VgraphException(isValidName(agentId), "Invalid agent_id: " ~ agentId);
        auto normRel = normalizeRelPath(relPath);
        auto ov = requireOverlay(overlayName);

        EditResult res;
        res.overlay = overlayName;
        res.relPath = normRel;
        res.agentId = agentId;

        ubyte[] prevRaw;
        string prevDigest;
        bool existed = false;
        string baseDigest = "";

        if (auto existing = normRel in ov.entries)
        {
            baseDigest = existing.baseSha256;
            if (!existing.deleted)
            {
                existed = true;
                prevDigest = existing.contentSha256;
                if (!blobs.has(prevDigest))
                    blobs.loadOneFromDir(blobsDir(), prevDigest);
                auto cached = blobs.tryGet(prevDigest);
                if (cached !is null)
                    prevRaw = cached.dup;
            }
        }
        else
        {
            existed = readBaseDisk(normRel, prevRaw, prevDigest);
            baseDigest = existed ? prevDigest : "";
        }

        const dedupBefore = blobs.dedupHits();
        auto newDigest = blobs.put(content);
        res.dedupHit = blobs.dedupHits() > dedupBefore;

        ++globalVersion;
        ov.currentVersion = globalVersion;
        ov.updatedAt = utcTimestamp();

        const OverlayOp op = existed ? OverlayOp.modify : OverlayOp.create;
        VfsEntry entry;
        entry.relPath = normRel;
        entry.contentSha256 = newDigest;
        entry.baseSha256 = baseDigest;
        entry.sizeBytes = content.length;
        entry.deleted = false;
        entry.dirty = true;
        entry.version_ = globalVersion;
        entry.lastAgentId = agentId;
        entry.op = op;
        ov.entries[normRel] = entry;

        res.op = op;
        res.snapshotVersion = globalVersion;
        res.baseSha256 = baseDigest;
        res.prevSha256 = prevDigest;
        res.newSha256 = newDigest;
        res.prevExists = existed;
        res.sizeBytes = content.length;
        res.prevIsText = existed && isLikelyUtf8Text(prevRaw);
        res.newIsText = isLikelyUtf8Text(content);
        if (res.prevIsText)
            res.prevText = cast(string) prevRaw.idup;
        if (res.newIsText)
            res.newText = cast(string) content.idup;
        return res;
    }

    /// Record an in-RAM delete tombstone in `overlayName`. Never touches `repoRoot`.
    EditResult deletePath(string overlayName, string relPath, string agentId = "agent")
    {
        enforce!VgraphException(overlayName != "base", "Cannot delete from 'base' directly; create an overlay first.");
        enforce!VgraphException(isValidName(agentId), "Invalid agent_id: " ~ agentId);
        auto normRel = normalizeRelPath(relPath);
        auto ov = requireOverlay(overlayName);

        ubyte[] prevRaw;
        string prevDigest;
        bool existed = false;
        string baseDigest = "";

        if (auto existing = normRel in ov.entries)
        {
            baseDigest = existing.baseSha256;
            if (!existing.deleted)
            {
                existed = true;
                prevDigest = existing.contentSha256;
                if (!blobs.has(prevDigest))
                    blobs.loadOneFromDir(blobsDir(), prevDigest);
                auto cached = blobs.tryGet(prevDigest);
                if (cached !is null)
                    prevRaw = cached.dup;
            }
        }
        else
        {
            existed = readBaseDisk(normRel, prevRaw, prevDigest);
            baseDigest = existed ? prevDigest : "";
        }

        enforce!VgraphException(existed, "Cannot delete non-existent path in overlay: " ~ normRel);

        ++globalVersion;
        ov.currentVersion = globalVersion;
        ov.updatedAt = utcTimestamp();

        VfsEntry entry;
        entry.relPath = normRel;
        entry.contentSha256 = "";
        entry.baseSha256 = baseDigest;
        entry.sizeBytes = 0;
        entry.deleted = true;
        entry.dirty = true;
        entry.version_ = globalVersion;
        entry.lastAgentId = agentId;
        entry.op = OverlayOp.delete_;
        ov.entries[normRel] = entry;

        EditResult res;
        res.overlay = overlayName;
        res.relPath = normRel;
        res.op = OverlayOp.delete_;
        res.snapshotVersion = globalVersion;
        res.baseSha256 = baseDigest;
        res.prevSha256 = prevDigest;
        res.newSha256 = "";
        res.prevExists = true;
        res.prevIsText = isLikelyUtf8Text(prevRaw);
        res.newIsText = true;
        if (res.prevIsText)
            res.prevText = cast(string) prevRaw.idup;
        res.newText = "";
        res.sizeBytes = 0;
        res.agentId = agentId;
        return res;
    }

    /// Record an explicit sign-off bound to the overlay's current snapshot version.
    SignoffRecord signoff(string overlayName, string agentId, SignoffStatus status, string note = "")
    {
        enforce!VgraphException(isValidName(agentId), "Invalid agent_id: " ~ agentId);
        auto ov = requireOverlay(overlayName);
        SignoffRecord rec;
        rec.agentId = agentId;
        rec.snapshotVersion = ov.currentVersion;
        rec.status = status;
        rec.note = note;
        rec.timestamp = utcTimestamp();
        ov.signoffs ~= rec;
        ov.updatedAt = utcTimestamp();
        return rec;
    }

    /// Build a validated conversion schema for dirty overlay entries.
    ConversionSchema buildConversionPlan(string overlayName, bool requireSignoff = true, bool force = false)
    {
        auto ov = requireOverlay(overlayName);
        bool approved, rejected;
        string[] approvers;
        ov.signoffStatusForVersion(ov.currentVersion, approved, rejected, approvers);

        if (signoffBlocksFlush(requireSignoff, force, approved, rejected))
        {
            if (rejected)
                throw new VgraphException("Overlay '" ~ overlayName ~ "' snapshot v"
                    ~ ov.currentVersion.to!string ~ " is explicitly rejected; flush refused.");
            throw new VgraphException("Overlay '" ~ overlayName ~ "' snapshot v"
                ~ ov.currentVersion.to!string ~ " has no agent sign-off; run `vgraph signoff` or pass `--force`.");
        }

        ConversionSchema schema;
        schema.overlayName = overlayName;
        schema.targetRepoRoot = repoRoot;
        schema.snapshotVersion = ov.currentVersion;
        schema.approvedBy = approvers;
        schema.forced = force && (!approved || rejected);

        foreach (e; ov.sortedEntries(true))
        {
            ConversionPlanItem item;
            item.relPath = e.relPath;
            item.op = e.op;
            item.contentSha256 = e.contentSha256;
            item.baseSha256 = e.baseSha256;
            item.sizeBytes = e.sizeBytes;
            item.version_ = e.version_;
            schema.items ~= item;
        }
        return schema;
    }

    /// Flush dirty overlay entries to `repoRoot` atomically (temp + fsync + rename).
    /// When `asyncWriter` is provided, writes are routed through the version-gated
    /// background writer and awaited before returning.
    FlushResult flushToDisk(string overlayName, bool requireSignoff = true, bool force = false,
                            bool doFsync = true, VersionGatedAsyncWriter asyncWriter = null)
    {
        auto ov = requireOverlay(overlayName);
        auto plan = buildConversionPlan(overlayName, requireSignoff, force);

        FlushResult res;
        res.schema = plan;
        res.asyncMode = asyncWriter !is null;
        res.timestamp = utcTimestamp();

        if (asyncWriter !is null)
        {
            const before = asyncWriter.stats();
            foreach (ref it; plan.items)
            {
                auto target = buildPath(repoRoot, it.relPath);
                const(ubyte)[] payload;
                if (it.op != OverlayOp.delete_)
                {
                    if (!blobs.has(it.contentSha256))
                        blobs.loadOneFromDir(blobsDir(), it.contentSha256);
                    payload = blobs.get(it.contentSha256);
                }
                asyncWriter.enqueue(overlayName, it.relPath, target,
                    it.contentSha256, payload, it.op == OverlayOp.delete_,
                    it.version_, doFsync, 0);
            }
            asyncWriter.waitIdle();
            const err = asyncWriter.lastError();
            enforce!VgraphException(err.length == 0, "Async flush failed: " ~ err);
            const after = asyncWriter.stats();
            res.writtenFiles = after.written - before.written;
            res.deletedFiles = after.deleted - before.deleted;
            res.fsyncCalls = after.fsyncCalls - before.fsyncCalls;
            res.staleRejected = after.staleRejected - before.staleRejected;
        }
        else
        {
            foreach (ref it; plan.items)
            {
                auto key = overlayName ~ "::" ~ it.relPath;
                const floorVer = (key in _flushedFloorByPath) ? _flushedFloorByPath[key] : 0UL;
                if (floorVer > 0 && it.version_ < floorVer)
                {
                    ++res.staleRejected;
                    continue;
                }
                auto target = buildPath(repoRoot, it.relPath);
                if (it.op == OverlayOp.delete_)
                {
                    if (exists(target) && isFile(target))
                    {
                        remove(target);
                        ++res.deletedFiles;
                    }
                }
                else
                {
                    if (!blobs.has(it.contentSha256))
                        blobs.loadOneFromDir(blobsDir(), it.contentSha256);
                    auto payload = blobs.get(it.contentSha256);
                    atomicWriteFile(target, payload, doFsync);
                    ++res.writtenFiles;
                    if (doFsync)
                        ++res.fsyncCalls;
                }
                if (it.version_ > floorVer)
                    _flushedFloorByPath[key] = it.version_;
            }
        }

        // Clear dirty flag only on entries not superseded by a newer concurrent edit.
        foreach (k, ref e; ov.entries)
        {
            if (e.dirty && e.version_ <= plan.snapshotVersion)
            {
                e.dirty = false;
                ov.entries[k] = e;
            }
        }
        if (plan.snapshotVersion > ov.flushedVersion)
            ov.flushedVersion = plan.snapshotVersion;
        ov.updatedAt = res.timestamp;

        ++flushCount;
        fsyncCount += res.fsyncCalls;
        filesWritten += res.writtenFiles;
        return res;
    }

    /// Merge dirty entries from `overlayName` into `targetOverlay` (default `"base"`).
    /// Does not write to `repoRoot` on disk.
    size_t mergeOverlay(string overlayName, string targetOverlay = "base")
    {
        enforce!VgraphException(overlayName != targetOverlay, "Cannot merge an overlay into itself.");
        auto src = requireOverlay(overlayName);
        auto dst = requireOverlay(targetOverlay);

        // Conflict check: reject if target modified the same path after src.baseVersion with a different digest.
        foreach (ref e; src.sortedEntries(true))
        {
            if (auto dp = e.relPath in dst.entries)
            {
                if (dp.version_ > src.baseVersion && dp.contentSha256 != e.contentSha256 && dp.deleted != e.deleted)
                {
                    throw new VgraphException("Merge conflict on '" ~ e.relPath
                        ~ "': target '" ~ targetOverlay ~ "' modified at v" ~ dp.version_.to!string
                        ~ " after '" ~ overlayName ~ "' base v" ~ src.baseVersion.to!string);
                }
            }
        }

        size_t merged = 0;
        ++globalVersion;
        foreach (ref e; src.sortedEntries(true))
        {
            VfsEntry copy = e;
            copy.version_ = globalVersion;
            copy.dirty = (targetOverlay != "base");
            dst.entries[e.relPath] = copy;
            ++merged;
        }
        dst.currentVersion = globalVersion;
        dst.updatedAt = utcTimestamp();
        return merged;
    }

    /// Remove an overlay without touching `repoRoot`.
    void dropOverlay(string overlayName)
    {
        enforce!VgraphException(overlayName != "base", "Cannot drop the 'base' overlay.");
        enforce!VgraphException((overlayName in overlays) !is null, "Overlay not found: " ~ overlayName);
        overlays.remove(overlayName);
    }

    /// Return sorted overlay names.
    string[] overlayNames() const
    {
        string[] names = overlays.keys;
        sort(names);
        return names;
    }

    /// Persist metadata and content-addressed blobs inside `stateDir` (outside `repoRoot`).
    void saveState() const
    {
        if (!exists(stateDir))
            mkdirRecurse(stateDir);
        blobs.persistToDir(blobsDir());

        JSONValue j = JSONValue.emptyObject;
        j["repo_root"] = repoRoot;
        j["state_dir"] = stateDir;
        j["global_version"] = globalVersion;
        j["flush_count"] = flushCount;
        j["fsync_count"] = fsyncCount;
        j["files_written"] = filesWritten;
        j["blob_count"] = blobs.blobCount();
        j["unique_bytes"] = blobs.totalUniqueBytes();
        j["logical_writes"] = blobs.logicalWrites();
        j["dedup_hits"] = blobs.dedupHits();

        JSONValue ovArr = JSONValue.emptyArray;
        foreach (name; overlayNames())
            ovArr.array ~= overlays[name].toJson();
        j["overlays"] = ovArr;

        JSONValue floors = JSONValue.emptyObject;
        foreach (k, v; _flushedFloorByPath)
            floors[k] = v;
        j["flushed_floor_by_path"] = floors;

        atomicWriteText(stateFilePath(), j.toPrettyString() ~ "\n", false);
    }

    /// Load VFS metadata from `stateDir/vfs-state.json`. Blobs are loaded lazily on demand.
    static RamVfs loadState(string stateDir, string repoRootOverride = "")
    {
        auto path = buildPath(normalizeAbsDir(stateDir), "vfs-state.json");
        enforce!VgraphException(exists(path), "vgraph state not found at: " ~ path ~ ". Run `vgraph init` first.");
        auto j = parseJSON(readTextUtf8(path));
        auto root = repoRootOverride.length > 0 ? repoRootOverride : jsonGetStr(j, "repo_root");
        auto vfs = new RamVfs(root, stateDir);
        vfs.globalVersion = jsonGetUlong(j, "global_version");
        vfs.flushCount = cast(size_t) jsonGetUlong(j, "flush_count");
        vfs.fsyncCount = cast(size_t) jsonGetUlong(j, "fsync_count");
        vfs.filesWritten = cast(size_t) jsonGetUlong(j, "files_written");
        vfs.overlays.clear();

        if (jsonHasKey(j, "overlays") && j.object["overlays"].type == JSONType.array)
        {
            foreach (item; j.object["overlays"].array)
            {
                auto ov = OverlayState.fromJson(item);
                vfs.overlays[ov.name] = ov;
            }
        }
        if (("base" in vfs.overlays) is null)
            vfs.overlays["base"] = new OverlayState("base", "", 0);

        if (jsonHasKey(j, "flushed_floor_by_path") && j.object["flushed_floor_by_path"].type == JSONType.object)
        {
            foreach (k, v; j.object["flushed_floor_by_path"].object)
            {
                if (v.type == JSONType.uinteger)
                    vfs._flushedFloorByPath[k] = v.uinteger;
                else if (v.type == JSONType.integer && v.integer >= 0)
                    vfs._flushedFloorByPath[k] = cast(ulong) v.integer;
            }
        }
        return vfs;
    }
}
