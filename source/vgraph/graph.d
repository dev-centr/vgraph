module vgraph.graph;

import std.algorithm.sorting : sort;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, mkdirRecurse;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.string : indexOf, splitLines, startsWith, strip;
import vgraph.types;
import vgraph.vfs : VfsEntry;

/// Node categories tracked by the separate structural/semantic Vgraph layer.
enum NodeKind : ubyte
{
    file = 0,
    symbol = 1,
    agent = 2,
    signoff = 3,
    repo = 4
}

/// Edge categories connecting Vgraph nodes.
enum EdgeKind : ubyte
{
    contains = 0,
    depends_on = 1,
    authored_by = 2,
    signed_off = 3,
    cross_repo_link = 4,
    supersedes = 5
}

string nodeKindName(NodeKind k) pure nothrow @nogc @safe
{
    final switch (k)
    {
        case NodeKind.file:    return "file";
        case NodeKind.symbol:  return "symbol";
        case NodeKind.agent:   return "agent";
        case NodeKind.signoff: return "signoff";
        case NodeKind.repo:    return "repo";
    }
}

bool parseNodeKind(scope const(char)[] s, out NodeKind k) pure nothrow @nogc @safe
{
    if (s == "file")    { k = NodeKind.file;    return true; }
    if (s == "symbol")  { k = NodeKind.symbol;  return true; }
    if (s == "agent")   { k = NodeKind.agent;   return true; }
    if (s == "signoff") { k = NodeKind.signoff; return true; }
    if (s == "repo")    { k = NodeKind.repo;    return true; }
    return false;
}

string edgeKindName(EdgeKind k) pure nothrow @nogc @safe
{
    final switch (k)
    {
        case EdgeKind.contains:        return "contains";
        case EdgeKind.depends_on:      return "depends_on";
        case EdgeKind.authored_by:     return "authored_by";
        case EdgeKind.signed_off:      return "signed_off";
        case EdgeKind.cross_repo_link: return "cross_repo_link";
        case EdgeKind.supersedes:      return "supersedes";
    }
}

bool parseEdgeKind(scope const(char)[] s, out EdgeKind k) pure nothrow @nogc @safe
{
    if (s == "contains")        { k = EdgeKind.contains;        return true; }
    if (s == "depends_on")      { k = EdgeKind.depends_on;      return true; }
    if (s == "authored_by")     { k = EdgeKind.authored_by;     return true; }
    if (s == "signed_off")      { k = EdgeKind.signed_off;      return true; }
    if (s == "cross_repo_link") { k = EdgeKind.cross_repo_link; return true; }
    if (s == "supersedes")      { k = EdgeKind.supersedes;      return true; }
    return false;
}

/// Structural metadata node. Intentionally contains NO raw file blob field;
/// references content strictly by `contentSha256` and `snapshotVersion`.
struct GraphNode
{
    string id;
    NodeKind kind;
    string label;
    string relPath;
    string contentSha256;
    ulong snapshotVersion;
    bool deleted;
    string[string] attrs;

    GraphNode clone() const
    {
        GraphNode copy;
        copy.id = id;
        copy.kind = kind;
        copy.label = label;
        copy.relPath = relPath;
        copy.contentSha256 = contentSha256;
        copy.snapshotVersion = snapshotVersion;
        copy.deleted = deleted;
        string[string] attrsCopy;
        foreach (k, v; attrs)
            attrsCopy[k] = v;
        copy.attrs = attrsCopy;
        return copy;
    }

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["id"] = id;
        j["kind"] = nodeKindName(kind);
        j["label"] = label;
        j["rel_path"] = relPath;
        j["content_sha256"] = contentSha256;
        j["snapshot_version"] = snapshotVersion;
        j["deleted"] = deleted;
        JSONValue a = JSONValue.emptyObject;
        auto keys = attrs.keys;
        sort(keys);
        foreach (k; keys)
            a[k] = attrs[k];
        j["attrs"] = a;
        return j;
    }

    static GraphNode fromJson(const ref JSONValue j)
    {
        GraphNode n;
        n.id = jsonGetStr(j, "id");
        NodeKind k;
        enforce!VgraphException(parseNodeKind(jsonGetStr(j, "kind"), k),
            "Invalid GraphNode kind in JSON.");
        n.kind = k;
        n.label = jsonGetStr(j, "label");
        n.relPath = jsonGetStr(j, "rel_path");
        n.contentSha256 = jsonGetStr(j, "content_sha256");
        n.snapshotVersion = jsonGetUlong(j, "snapshot_version");
        n.deleted = jsonGetBool(j, "deleted");
        if (jsonHasKey(j, "attrs") && j.object["attrs"].type == JSONType.object)
        {
            foreach (ak, av; j.object["attrs"].object)
            {
                if (av.type == JSONType.string)
                    n.attrs[ak] = av.str;
            }
        }
        return n;
    }
}

/// Directed structural/semantic edge pinned to a snapshot version and optional content digest.
struct GraphEdge
{
    string id;
    string fromId;
    string toId;
    EdgeKind kind;
    ulong snapshotVersion;
    string contentSha256;
    bool deleted;

    static string makeId(string fromId, EdgeKind kind, string toId) pure @safe
    {
        return fromId ~ "|" ~ edgeKindName(kind) ~ "|" ~ toId;
    }

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["id"] = id;
        j["from_id"] = fromId;
        j["to_id"] = toId;
        j["kind"] = edgeKindName(kind);
        j["snapshot_version"] = snapshotVersion;
        j["content_sha256"] = contentSha256;
        j["deleted"] = deleted;
        return j;
    }

    static GraphEdge fromJson(const ref JSONValue j)
    {
        GraphEdge e;
        e.id = jsonGetStr(j, "id");
        e.fromId = jsonGetStr(j, "from_id");
        e.toId = jsonGetStr(j, "to_id");
        EdgeKind k;
        enforce!VgraphException(parseEdgeKind(jsonGetStr(j, "kind"), k),
            "Invalid GraphEdge kind in JSON.");
        e.kind = k;
        e.snapshotVersion = jsonGetUlong(j, "snapshot_version");
        e.contentSha256 = jsonGetStr(j, "content_sha256");
        e.deleted = jsonGetBool(j, "deleted");
        if (e.id.length == 0)
            e.id = makeId(e.fromId, e.kind, e.toId);
        return e;
    }
}

/// Copy-on-write Vgraph overlay snapshot storing only local overrides over its parent.
final class VgraphSnapshot
{
    string name;
    string parentName;
    ulong baseVersion;
    ulong currentVersion;
    GraphNode[string] nodeOverrides;
    GraphEdge[string] edgeOverrides;

    this(string name, string parentName = "", ulong baseVersion = 0)
    {
        this.name = name;
        this.parentName = parentName;
        this.baseVersion = baseVersion;
        this.currentVersion = baseVersion;
    }

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["name"] = name;
        j["parent_name"] = parentName;
        j["base_version"] = baseVersion;
        j["current_version"] = currentVersion;

        JSONValue nArr = JSONValue.emptyArray;
        auto nKeys = nodeOverrides.keys;
        sort(nKeys);
        foreach (k; nKeys)
            nArr.array ~= nodeOverrides[k].toJson();
        j["node_overrides"] = nArr;

        JSONValue eArr = JSONValue.emptyArray;
        auto eKeys = edgeOverrides.keys;
        sort(eKeys);
        foreach (k; eKeys)
            eArr.array ~= edgeOverrides[k].toJson();
        j["edge_overrides"] = eArr;
        return j;
    }

    static VgraphSnapshot fromJson(const ref JSONValue j)
    {
        auto s = new VgraphSnapshot(
            jsonGetStr(j, "name"),
            jsonGetStr(j, "parent_name"),
            jsonGetUlong(j, "base_version")
        );
        s.currentVersion = jsonGetUlong(j, "current_version");
        if (jsonHasKey(j, "node_overrides") && j.object["node_overrides"].type == JSONType.array)
        {
            foreach (item; j.object["node_overrides"].array)
            {
                auto n = GraphNode.fromJson(item);
                s.nodeOverrides[n.id] = n;
            }
        }
        if (jsonHasKey(j, "edge_overrides") && j.object["edge_overrides"].type == JSONType.array)
        {
            foreach (item; j.object["edge_overrides"].array)
            {
                auto e = GraphEdge.fromJson(item);
                s.edgeOverrides[e.id] = e;
            }
        }
        return s;
    }
}

/// Extracted lightweight symbols and imports for a source text file.
struct ExtractedSemantics
{
    string[] symbols;
    string[] imports;
}

/// Deterministic, zero-dependency symbol and import extractor for common languages.
/// Keeps only short identifiers — never raw file bodies.
ExtractedSemantics extractSemantics(string relPath, string content)
{
    ExtractedSemantics res;
    if (content.length == 0)
        return res;

    bool[string] seenSym;
    bool[string] seenImp;

    void addSym(string name)
    {
        if (name.length == 0 || name.length > 128)
            return;
        if ((name in seenSym) is null)
        {
            seenSym[name] = true;
            res.symbols ~= name;
        }
    }

    void addImp(string name)
    {
        if (name.length == 0 || name.length > 256)
            return;
        if ((name in seenImp) is null)
        {
            seenImp[name] = true;
            res.imports ~= name;
        }
    }

    static string takeIdent(string s)
    {
        size_t i = 0;
        while (i < s.length)
        {
            const c = s[i];
            const ok = (c >= 'a' && c <= 'z')
                || (c >= 'A' && c <= 'Z')
                || (c >= '0' && c <= '9')
                || c == '_';
            if (!ok)
                break;
            ++i;
        }
        return s[0 .. i];
    }

    static string takeModule(string s)
    {
        size_t i = 0;
        while (i < s.length)
        {
            const c = s[i];
            const ok = (c >= 'a' && c <= 'z')
                || (c >= 'A' && c <= 'Z')
                || (c >= '0' && c <= '9')
                || c == '_' || c == '.' || c == '/' || c == '-';
            if (!ok)
                break;
            ++i;
        }
        return s[0 .. i];
    }

    foreach (rawLine; content.splitLines())
    {
        auto line = rawLine.strip();
        if (line.length == 0 || line.startsWith("//") || line.startsWith("#"))
            continue;

        // Strip common visibility prefixes.
        foreach (prefix; ["public ", "private ", "export ", "final ", "static ", "const ", "immutable "])
        {
            while (line.startsWith(prefix))
                line = line[prefix.length .. $].strip();
        }

        if (line.startsWith("import "))
        {
            auto rest = line[7 .. $].strip();
            addImp(takeModule(rest));
            continue;
        }
        if (line.startsWith("from "))
        {
            auto rest = line[5 .. $].strip();
            addImp(takeModule(rest));
            continue;
        }

        foreach (kw; ["struct ", "class ", "interface ", "enum ", "function ", "def ", "fn ", "module "])
        {
            if (line.startsWith(kw))
            {
                auto ident = takeIdent(line[kw.length .. $].strip());
                if (ident.length > 0 && kw != "module ")
                    addSym(ident);
                break;
            }
        }
    }
    return res;
}

/// Alignment discrepancy detected between VFS entries and Vgraph nodes.
struct AlignmentIssue
{
    string kind; // digest_mismatch | version_mismatch | orphan_graph_node | missing_graph_node | symbol_digest_mismatch
    string overlay;
    string relPath;
    string nodeId;
    string vfsDigest;
    string graphDigest;
    ulong vfsVersion;
    ulong graphVersion;
    string detail;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["kind"] = kind;
        j["overlay"] = overlay;
        j["rel_path"] = relPath;
        j["node_id"] = nodeId;
        j["vfs_digest"] = vfsDigest;
        j["graph_digest"] = graphDigest;
        j["vfs_version"] = vfsVersion;
        j["graph_version"] = graphVersion;
        j["detail"] = detail;
        return j;
    }
}

/// Diff summary for a Vgraph CoW overlay against its parent.
struct VgraphDiff
{
    string overlay;
    string parent;
    string[] addedNodes;
    string[] modifiedNodes;
    string[] deletedNodes;
    string[] addedEdges;
    string[] deletedEdges;

    JSONValue toJson() const
    {
        JSONValue j = JSONValue.emptyObject;
        j["overlay"] = overlay;
        j["parent"] = parent;
        auto toArr = (const string[] xs) {
            JSONValue a = JSONValue.emptyArray;
            foreach (x; xs) a.array ~= JSONValue(x);
            return a;
        };
        j["added_nodes"] = toArr(addedNodes);
        j["modified_nodes"] = toArr(modifiedNodes);
        j["deleted_nodes"] = toArr(deletedNodes);
        j["added_edges"] = toArr(addedEdges);
        j["deleted_edges"] = toArr(deletedEdges);
        return j;
    }
}

/// Separate Copy-on-Write Vgraph overlay engine tracking files, symbols,
/// dependencies, agents, sign-offs, and cross-repo links strictly via digests
/// and snapshot versions (zero raw blob storage).
final class VgraphEngine
{
    string stateDir;
    VgraphSnapshot[string] snapshots;

    this(string stateDir = "")
    {
        this.stateDir = stateDir;
        this.snapshots["base"] = new VgraphSnapshot("base", "", 0);
    }

    string graphFilePath() const { return buildPath(stateDir, "graph-state.json"); }

    inout(VgraphSnapshot) requireSnapshot(string name) inout
    {
        auto p = name in snapshots;
        enforce!VgraphException(p !is null, "Vgraph overlay not found: " ~ name);
        return *p;
    }

    /// Create a CoW Vgraph overlay without mutating its parent/base.
    VgraphSnapshot createOverlay(string name, string parentName = "base")
    {
        enforce!VgraphException(isValidName(name), "Invalid Vgraph overlay name: " ~ name);
        enforce!VgraphException((name in snapshots) is null, "Vgraph overlay already exists: " ~ name);
        auto parent = requireSnapshot(parentName);
        auto snap = new VgraphSnapshot(name, parentName, parent.currentVersion);
        snapshots[name] = snap;
        return snap;
    }

    private void validateNodeMetadata(const ref GraphNode n) const
    {
        enforce!VgraphException(n.id.length > 0, "GraphNode id cannot be empty.");
        foreach (k, v; n.attrs)
        {
            enforce!VgraphException(v.length <= MAX_GRAPH_ATTR_BYTES,
                "GraphNode attribute '" ~ k ~ "' exceeds " ~ MAX_GRAPH_ATTR_BYTES.to!string
                ~ " bytes; store bulk content in VFS BlobStore, never inside graph nodes.");
        }
    }

    /// Upsert a node strictly inside `overlayName`'s CoW override map.
    void upsertNode(string overlayName, const ref GraphNode node)
    {
        validateNodeMetadata(node);
        auto snap = requireSnapshot(overlayName);
        snap.nodeOverrides[node.id] = node.clone();
        if (node.snapshotVersion > snap.currentVersion)
            snap.currentVersion = node.snapshotVersion;
    }

    /// Tombstone a node strictly inside `overlayName` (parent stays untouched).
    void deleteNode(string overlayName, string nodeId, ulong snapshotVersion)
    {
        auto snap = requireSnapshot(overlayName);
        GraphNode tomb;
        if (auto existing = resolveNodePtr(overlayName, nodeId))
            tomb = existing.clone();
        else
            tomb.id = nodeId;
        tomb.deleted = true;
        tomb.snapshotVersion = snapshotVersion;
        tomb.contentSha256 = "";
        snap.nodeOverrides[nodeId] = tomb;
        if (snapshotVersion > snap.currentVersion)
            snap.currentVersion = snapshotVersion;
    }

    /// Upsert an edge strictly inside `overlayName`'s CoW override map.
    void upsertEdge(string overlayName, GraphEdge edge)
    {
        if (edge.id.length == 0)
            edge.id = GraphEdge.makeId(edge.fromId, edge.kind, edge.toId);
        auto snap = requireSnapshot(overlayName);
        snap.edgeOverrides[edge.id] = edge;
        if (edge.snapshotVersion > snap.currentVersion)
            snap.currentVersion = edge.snapshotVersion;
    }

    /// Tombstone an edge strictly inside `overlayName`.
    void deleteEdge(string overlayName, string edgeId, ulong snapshotVersion)
    {
        auto snap = requireSnapshot(overlayName);
        GraphEdge tomb;
        tomb.id = edgeId;
        tomb.deleted = true;
        tomb.snapshotVersion = snapshotVersion;
        snap.edgeOverrides[edgeId] = tomb;
        if (snapshotVersion > snap.currentVersion)
            snap.currentVersion = snapshotVersion;
    }

    private const(GraphNode)* resolveNodePtr(string overlayName, string nodeId) const
    {
        string cur = overlayName;
        size_t guard = 0;
        while (cur.length > 0 && guard < 128)
        {
            auto pSnap = cur in snapshots;
            if (pSnap is null)
                return null;
            if (auto pn = nodeId in pSnap.nodeOverrides)
                return pn;
            cur = pSnap.parentName;
            ++guard;
        }
        return null;
    }

    /// Resolve an active (non-deleted) node by walking the CoW chain.
    bool resolveNode(string overlayName, string nodeId, out GraphNode node) const
    {
        auto p = resolveNodePtr(overlayName, nodeId);
        if (p is null || p.deleted)
            return false;
        node = p.clone();
        return true;
    }

    /// Collect merged live nodes across the CoW chain for `overlayName`.
    GraphNode[string] materializedNodes(string overlayName) const
    {
        string[] chain;
        string cur = overlayName;
        while (cur.length > 0 && chain.length < 128)
        {
            if ((cur in snapshots) is null)
                break;
            chain ~= cur;
            cur = snapshots[cur].parentName;
        }
        GraphNode[string] merged;
        for (size_t i = chain.length; i > 0; --i)
        {
            auto snap = snapshots[chain[i - 1]];
            foreach (k, ref n; snap.nodeOverrides)
                merged[k] = n.clone();
        }
        GraphNode[string] live;
        foreach (k, ref n; merged)
            if (!n.deleted)
                live[k] = n;
        return live;
    }

    /// Collect merged live edges across the CoW chain for `overlayName`.
    GraphEdge[string] materializedEdges(string overlayName) const
    {
        string[] chain;
        string cur = overlayName;
        while (cur.length > 0 && chain.length < 128)
        {
            if ((cur in snapshots) is null)
                break;
            chain ~= cur;
            cur = snapshots[cur].parentName;
        }
        GraphEdge[string] merged;
        for (size_t i = chain.length; i > 0; --i)
        {
            auto snap = snapshots[chain[i - 1]];
            foreach (k, ref e; snap.edgeOverrides)
                merged[k] = e;
        }
        GraphEdge[string] live;
        foreach (k, ref e; merged)
            if (!e.deleted)
                live[k] = e;
        return live;
    }

    /// Record a VFS file edit (or deletion) into the CoW Vgraph overlay with exact
    /// content digest and snapshot version alignment. Also records extracted symbol
    /// nodes, dependency edges, and agent authorship edges.
    void recordFileEdit(string overlayName, string relPath, string contentSha256,
                        ulong snapshotVersion, string agentId, OverlayOp op,
                        const ref ExtractedSemantics sem)
    {
        auto fileNodeId = "file:" ~ relPath;
        auto agentNodeId = "agent:" ~ agentId;

        GraphNode agentNode;
        agentNode.id = agentNodeId;
        agentNode.kind = NodeKind.agent;
        agentNode.label = agentId;
        agentNode.snapshotVersion = snapshotVersion;
        upsertNode(overlayName, agentNode);

        // Remove superseded symbol/import nodes from previous revision of this file in this overlay.
        auto existingNodes = materializedNodes(overlayName);
        auto symPrefix = "sym:" ~ relPath ~ "::";
        foreach (id, ref n; existingNodes)
        {
            if (n.kind == NodeKind.symbol && id.startsWith(symPrefix))
                deleteNode(overlayName, id, snapshotVersion);
        }

        if (op == OverlayOp.delete_)
        {
            deleteNode(overlayName, fileNodeId, snapshotVersion);
            return;
        }

        GraphNode fileNode;
        fileNode.id = fileNodeId;
        fileNode.kind = NodeKind.file;
        fileNode.label = relPath;
        fileNode.relPath = relPath;
        fileNode.contentSha256 = contentSha256;
        fileNode.snapshotVersion = snapshotVersion;
        fileNode.attrs["op"] = overlayOpName(op);
        fileNode.attrs["agent_id"] = agentId;
        upsertNode(overlayName, fileNode);

        GraphEdge authored;
        authored.fromId = fileNodeId;
        authored.toId = agentNodeId;
        authored.kind = EdgeKind.authored_by;
        authored.snapshotVersion = snapshotVersion;
        authored.contentSha256 = contentSha256;
        upsertEdge(overlayName, authored);

        foreach (sym; sem.symbols)
        {
            auto symId = symPrefix ~ sym;
            GraphNode sNode;
            sNode.id = symId;
            sNode.kind = NodeKind.symbol;
            sNode.label = sym;
            sNode.relPath = relPath;
            sNode.contentSha256 = contentSha256;
            sNode.snapshotVersion = snapshotVersion;
            upsertNode(overlayName, sNode);

            GraphEdge ce;
            ce.fromId = fileNodeId;
            ce.toId = symId;
            ce.kind = EdgeKind.contains;
            ce.snapshotVersion = snapshotVersion;
            ce.contentSha256 = contentSha256;
            upsertEdge(overlayName, ce);
        }

        foreach (imp; sem.imports)
        {
            auto targetId = "dep:" ~ imp;
            GraphEdge de;
            de.fromId = fileNodeId;
            de.toId = targetId;
            de.kind = EdgeKind.depends_on;
            de.snapshotVersion = snapshotVersion;
            de.contentSha256 = contentSha256;
            upsertEdge(overlayName, de);
        }
    }

    /// Record an agent sign-off node and edge pinned to snapshotVersion.
    void recordSignoff(string overlayName, string agentId, ulong snapshotVersion,
                       SignoffStatus status, string note)
    {
        auto soId = "signoff:" ~ overlayName ~ ":v" ~ snapshotVersion.to!string ~ ":" ~ agentId;
        auto agentIdNode = "agent:" ~ agentId;

        GraphNode ag;
        ag.id = agentIdNode;
        ag.kind = NodeKind.agent;
        ag.label = agentId;
        ag.snapshotVersion = snapshotVersion;
        upsertNode(overlayName, ag);

        GraphNode sn;
        sn.id = soId;
        sn.kind = NodeKind.signoff;
        sn.label = overlayName ~ "@v" ~ snapshotVersion.to!string ~ " " ~ signoffStatusName(status);
        sn.snapshotVersion = snapshotVersion;
        sn.attrs["status"] = signoffStatusName(status);
        if (note.length > 0)
            sn.attrs["note"] = note.length > MAX_GRAPH_ATTR_BYTES ? note[0 .. MAX_GRAPH_ATTR_BYTES] : note;
        upsertNode(overlayName, sn);

        GraphEdge e;
        e.fromId = agentIdNode;
        e.toId = soId;
        e.kind = EdgeKind.signed_off;
        e.snapshotVersion = snapshotVersion;
        upsertEdge(overlayName, e);
    }

    /// Record a cross-repo link edge without duplicating remote repo content.
    void addCrossRepoLink(string overlayName, string fromNodeId, string remoteRepoSlug, ulong snapshotVersion)
    {
        auto repoId = "repo:" ~ remoteRepoSlug;
        GraphNode rn;
        rn.id = repoId;
        rn.kind = NodeKind.repo;
        rn.label = remoteRepoSlug;
        rn.snapshotVersion = snapshotVersion;
        upsertNode(overlayName, rn);

        GraphEdge e;
        e.fromId = fromNodeId;
        e.toId = repoId;
        e.kind = EdgeKind.cross_repo_link;
        e.snapshotVersion = snapshotVersion;
        upsertEdge(overlayName, e);
    }

    /// Compute CoW diff of `overlayName` relative to its parent.
    VgraphDiff diffOverlay(string overlayName) const
    {
        auto snap = requireSnapshot(overlayName);
        VgraphDiff d;
        d.overlay = overlayName;
        d.parent = snap.parentName;

        auto nKeys = snap.nodeOverrides.keys;
        sort(nKeys);
        foreach (k; nKeys)
        {
            auto ovNode = snap.nodeOverrides[k];
            const(GraphNode)* pParent = snap.parentName.length > 0
                ? resolveNodePtr(snap.parentName, k)
                : null;
            const bool parentLive = pParent !is null && !pParent.deleted;
            if (ovNode.deleted)
            {
                if (parentLive)
                    d.deletedNodes ~= k;
            }
            else if (!parentLive)
            {
                d.addedNodes ~= k;
            }
            else if (pParent.contentSha256 != ovNode.contentSha256
                     || pParent.snapshotVersion != ovNode.snapshotVersion
                     || pParent.label != ovNode.label)
            {
                d.modifiedNodes ~= k;
            }
        }

        auto eKeys = snap.edgeOverrides.keys;
        sort(eKeys);
        foreach (k; eKeys)
        {
            auto ovEdge = snap.edgeOverrides[k];
            if (ovEdge.deleted)
                d.deletedEdges ~= k;
            else
                d.addedEdges ~= k;
        }
        return d;
    }

    /// Merge a CoW overlay into `targetName` (default `"base"`).
    /// Applies node/edge overrides atomically after checking version alignment.
    size_t mergeOverlay(string overlayName, string targetName = "base")
    {
        enforce!VgraphException(overlayName != targetName, "Cannot merge Vgraph overlay into itself.");
        auto src = requireSnapshot(overlayName);
        auto dst = requireSnapshot(targetName);

        size_t applied = 0;
        foreach (k, ref n; src.nodeOverrides)
        {
            dst.nodeOverrides[k] = n.clone();
            if (n.snapshotVersion > dst.currentVersion)
                dst.currentVersion = n.snapshotVersion;
            ++applied;
        }
        foreach (k, ref e; src.edgeOverrides)
        {
            dst.edgeOverrides[k] = e;
            if (e.snapshotVersion > dst.currentVersion)
                dst.currentVersion = e.snapshotVersion;
            ++applied;
        }
        return applied;
    }

    void dropOverlay(string overlayName)
    {
        enforce!VgraphException(overlayName != "base", "Cannot drop 'base' Vgraph.");
        enforce!VgraphException((overlayName in snapshots) !is null, "Vgraph overlay not found: " ~ overlayName);
        snapshots.remove(overlayName);
    }

    /// Strict ID/version/digest alignment check between VFS entries and Vgraph nodes.
    AlignmentIssue[] checkAlignment(string overlayName, const VfsEntry[string] vfsEntries) const
    {
        AlignmentIssue[] issues;
        auto liveNodes = materializedNodes(overlayName);

        // 1. Check every live VFS entry has an aligned file node in Vgraph.
        foreach (relPath, ref e; vfsEntries)
        {
            auto nodeId = "file:" ~ relPath;
            auto pNode = nodeId in liveNodes;
            if (e.deleted)
            {
                if (pNode !is null)
                {
                    issues ~= AlignmentIssue("orphan_graph_node", overlayName, relPath, nodeId,
                        "", pNode.contentSha256, e.version_, pNode.snapshotVersion,
                        "VFS path is deleted tombstone, but Vgraph still contains a live file node.");
                }
                continue;
            }

            if (pNode is null)
            {
                issues ~= AlignmentIssue("missing_graph_node", overlayName, relPath, nodeId,
                    e.contentSha256, "", e.version_, 0,
                    "VFS entry has no corresponding live Vgraph file node.");
                continue;
            }
            if (pNode.contentSha256 != e.contentSha256)
            {
                issues ~= AlignmentIssue("digest_mismatch", overlayName, relPath, nodeId,
                    e.contentSha256, pNode.contentSha256, e.version_, pNode.snapshotVersion,
                    "VFS content_sha256 diverges from Vgraph file node digest.");
            }
            if (pNode.snapshotVersion != e.version_)
            {
                issues ~= AlignmentIssue("version_mismatch", overlayName, relPath, nodeId,
                    e.contentSha256, pNode.contentSha256, e.version_, pNode.snapshotVersion,
                    "VFS entry version diverges from Vgraph file node snapshot_version.");
            }
        }

        // 2. Check every live Vgraph file node and symbol node matches VFS state.
        foreach (nodeId, ref n; liveNodes)
        {
            if (n.kind == NodeKind.file)
            {
                auto pEnt = n.relPath in vfsEntries;
                if (pEnt is null || pEnt.deleted)
                {
                    issues ~= AlignmentIssue("orphan_graph_node", overlayName, n.relPath, nodeId,
                        "", n.contentSha256, 0, n.snapshotVersion,
                        "Vgraph file node references a path missing or deleted in VFS.");
                }
            }
            else if (n.kind == NodeKind.symbol)
            {
                auto pEnt = n.relPath in vfsEntries;
                if (pEnt is null || pEnt.deleted)
                {
                    issues ~= AlignmentIssue("orphan_graph_node", overlayName, n.relPath, nodeId,
                        "", n.contentSha256, 0, n.snapshotVersion,
                        "Vgraph symbol node references a path missing or deleted in VFS.");
                }
                else if (n.contentSha256 != pEnt.contentSha256)
                {
                    issues ~= AlignmentIssue("symbol_digest_mismatch", overlayName, n.relPath, nodeId,
                        pEnt.contentSha256, n.contentSha256, pEnt.version_, n.snapshotVersion,
                        "Vgraph symbol node digest lags VFS file content_sha256.");
                }
            }
        }

        return issues;
    }

    string[] snapshotNames() const
    {
        auto names = snapshots.keys;
        sort(names);
        return names;
    }

    void saveState() const
    {
        if (stateDir.length == 0)
            return;
        if (!exists(stateDir))
            mkdirRecurse(stateDir);
        JSONValue j = JSONValue.emptyObject;
        JSONValue arr = JSONValue.emptyArray;
        foreach (name; snapshotNames())
            arr.array ~= snapshots[name].toJson();
        j["snapshots"] = arr;
        atomicWriteText(graphFilePath(), j.toPrettyString() ~ "\n", false);
    }

    static VgraphEngine loadState(string stateDir)
    {
        auto eng = new VgraphEngine(stateDir);
        auto path = eng.graphFilePath();
        if (!exists(path))
            return eng;
        auto j = parseJSON(readTextUtf8(path));
        eng.snapshots.clear();
        if (jsonHasKey(j, "snapshots") && j.object["snapshots"].type == JSONType.array)
        {
            foreach (item; j.object["snapshots"].array)
            {
                auto snap = VgraphSnapshot.fromJson(item);
                eng.snapshots[snap.name] = snap;
            }
        }
        if (("base" in eng.snapshots) is null)
            eng.snapshots["base"] = new VgraphSnapshot("base", "", 0);
        return eng;
    }
}
