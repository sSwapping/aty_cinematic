-- Server-side project storage: JSON files via SaveResourceFile / LoadResourceFile.
-- SaveResourceFile cannot create folders, so data/projects ships with a KEEP file. A failed write
-- is logged with the full path and the reason the server gave: nil means FXServer refused the
-- write itself, false means the operating system could not create the file.
Storage = {}
local RES = GetCurrentResourceName()
local S = CineSchema

local index = nil          -- { { id, name, created, updated, bytes, shots } ... }
local counter = 0

local function log(fmt, ...)
    print(('^3[%s] ' .. fmt .. '^7'):format(RES, ...))
end

local explained = false

local function writeFile(path, data)
    local ok = SaveResourceFile(RES, path, data, -1)
    if ok then return true end
    local full = (GetResourcePath(RES) or '?') .. '/' .. path
    print(('^1[%s] COULD NOT WRITE %s^7'):format(RES, full))
    if explained then return false end
    explained = true
    if ok == nil then
        -- the native answers nil when FXServer's own check refuses the write, before the disk is touched
        print(('^3[%s] FXServer refused this write before it reached the disk. Update the server artifact; if it still happens, report it with this line.^7'):format(RES))
    else
        -- false: the file could not be created on disk; the native gives no reason, these are the two there are
        print(('^3[%s] The server could not create that file. Projects cannot be saved until one of these is fixed:^7'):format(RES))
        print('^3  1. The folder in that path does not exist. Check that exact path: a second copy of the resource may be the one that is running.^7')
        print('^3  2. The folder exists, but the account the server runs as is not allowed to write in it.^7')
        print('^3     Linux: give the resource folder to that account, for example  chown -R <server user> <resource folder>^7')
        print('^3     Windows: the folder must not be read-only or guarded by "Controlled folder access" (Windows Security).^7')
    end
    return false
end

local function projectPath(id) return 'data/projects/' .. id .. '.json' end
local function takePath(id, takeId) return ('data/takes/%s__%s.json'):format(id, takeId) end
local function backupPath(id) return 'data/projects/' .. id .. '.bak.json' end

local function loadIndex()
    if index then return index end
    index = {}
    local raw = LoadResourceFile(RES, 'data/index.json')
    if raw and raw ~= '' then
        local ok, decoded = pcall(json.decode, raw)
        if ok and type(decoded) == 'table' then
            for i = 1, #decoded do
                local e = decoded[i]
                if type(e) == 'table' and S.Id(e.id) then
                    index[#index + 1] = {
                        id = e.id,
                        name = S.Name(e.name, 'Untitled'),
                        created = math.floor(S.Num(e.created, 0, 4e9, 0)),
                        updated = math.floor(S.Num(e.updated, 0, 4e9, 0)),
                        bytes = math.floor(S.Num(e.bytes, 0, 1e9, 0)),
                        shots = math.floor(S.Num(e.shots, 0, 1e6, 0)),
                        takes = {},     -- ids of the recordings that have a file
                    }
                    local entry = index[#index]
                    if type(e.takes) == 'table' then
                        for j = 1, math.min(#e.takes, Config.Take.MaxPerProject) do
                            if S.Id(e.takes[j]) then entry.takes[#entry.takes + 1] = e.takes[j] end
                        end
                    end
                end
            end
        else
            log('data/index.json is not valid JSON, starting with an empty index')
        end
    end
    return index
end

local function saveIndex()
    return writeFile('data/index.json', json.encode(index or {}))
end

local function find(id)
    for i, e in ipairs(loadIndex()) do
        if e.id == id then return e, i end
    end
    return nil
end

function Storage.NewId()
    loadIndex()
    local id
    repeat
        counter = counter + 1
        id = ('p_%d_%d'):format(os.time(), counter)
    until not find(id)
    return id
end

--- Copy of the index for a client list (no internals leaked by reference).
function Storage.List()
    local out = {}
    for _, e in ipairs(loadIndex()) do
        out[#out + 1] = { id = e.id, name = e.name, updated = e.updated, shots = e.shots, bytes = e.bytes }
    end
    table.sort(out, function(a, b) return a.updated > b.updated end)
    return out
end

function Storage.Exists(id)
    return find(id) ~= nil
end

--- Create an empty project. Returns id or nil, reason.
function Storage.Create(name)
    loadIndex()
    if #index >= Config.Storage.MaxProjects then return nil, 'max_projects' end
    local id = Storage.NewId()
    local now = os.time()
    local doc = S.NewProject(id, name, now)
    local enc = json.encode(doc)
    if not writeFile(projectPath(id), enc) then return nil, 'write_failed' end
    index[#index + 1] = { id = id, name = doc.name, created = now, updated = now, bytes = #enc, shots = 0, takes = {} }
    if not saveIndex() then return nil, 'write_failed' end
    return id, doc
end

--- Read the raw JSON string of a project, or nil.
function Storage.Read(id)
    if not S.Id(id) or not find(id) then return nil end
    local raw = LoadResourceFile(RES, projectPath(id))
    if not raw or raw == '' then return nil end
    return raw
end

--- Validate + write a sanitized project. Returns ok, reason, bytes, savedAt.
function Storage.Save(id, rawJson)
    if not S.Id(id) then return false, 'bad_id' end
    local entry = find(id)
    if not entry then return false, 'unknown_project' end
    if type(rawJson) ~= 'string' or #rawJson == 0 then return false, 'bad_payload' end
    if #rawJson > Config.Storage.MaxProjectBytes then return false, 'too_large' end
    local ok, decoded = pcall(json.decode, rawJson)
    if not ok or type(decoded) ~= 'table' then return false, 'bad_json' end
    local doc, why = S.Project(decoded)
    if not doc then return false, why or 'bad_schema' end
    if doc.id ~= id then return false, 'id_mismatch' end

    local now = os.time()
    doc.created = entry.created
    doc.updated = now
    local enc = json.encode(doc)
    if #enc > Config.Storage.MaxProjectBytes then return false, 'too_large' end

    if Config.Storage.Backup then
        local prev = LoadResourceFile(RES, projectPath(id))
        if prev and prev ~= '' then writeFile(backupPath(id), prev) end
    end
    if not writeFile(projectPath(id), enc) then return false, 'write_failed' end

    entry.name = doc.name
    entry.updated = now
    entry.bytes = #enc
    entry.shots = #doc.shots
    saveIndex()
    return true, nil, #enc, now
end

function Storage.Rename(id, name)
    local entry = find(id)
    if not entry then return false, 'unknown_project' end
    local nm = S.Name(name, nil)
    if not nm then return false, 'bad_name' end
    local raw = Storage.Read(id)
    if raw then
        local ok, decoded = pcall(json.decode, raw)
        if ok and type(decoded) == 'table' then
            decoded.name = nm
            local doc = S.Project(decoded)
            if doc then
                if not writeFile(projectPath(id), json.encode(doc)) then return false, 'write_failed' end
            end
        end
    end
    entry.name = nm
    saveIndex()
    return true
end

function Storage.Duplicate(id, newName)
    local entry = find(id)
    if not entry then return nil, 'unknown_project' end
    loadIndex()
    if #index >= Config.Storage.MaxProjects then return nil, 'max_projects' end
    local raw = Storage.Read(id)
    if not raw then return nil, 'missing_file' end
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= 'table' then return nil, 'bad_json' end
    local used = {}     -- recordings the copy still plays
    if type(decoded.shots) == 'table' then
        for _, sh in ipairs(decoded.shots) do
            local ref = type(sh) == 'table' and S.TakeRef(sh.take) or nil
            if ref then used[ref.id] = true end
        end
    end
    local newId = Storage.NewId()
    decoded.id = newId
    decoded.name = S.Name(newName, nil) or (entry.name .. ' copy')
    local doc = S.Project(decoded)
    if not doc then return nil, 'bad_schema' end
    local now = os.time()
    doc.created, doc.updated = now, now
    local enc = json.encode(doc)
    if not writeFile(projectPath(newId), enc) then return nil, 'write_failed' end
    local takes = {}
    for _, takeId in ipairs(entry.takes or {}) do
        local raw = used[takeId] and LoadResourceFile(RES, takePath(id, takeId)) or nil
        if raw and raw ~= '' and writeFile(takePath(newId, takeId), raw) then takes[#takes + 1] = takeId end
    end
    index[#index + 1] = { id = newId, name = doc.name, created = now, updated = now, bytes = #enc, shots = #doc.shots, takes = takes }
    saveIndex()
    return newId
end

--- Files cannot be removed from a resource folder through the API: the entry leaves the index and
--- the file content is emptied (an empty file is treated as missing).
function Storage.Delete(id)
    local _, i = find(id)
    if not i then return false, 'unknown_project' end
    for _, takeId in ipairs(index[i].takes or {}) do writeFile(takePath(id, takeId), '') end
    writeFile(projectPath(id), '')
    writeFile(backupPath(id), '')
    table.remove(index, i)
    saveIndex()
    return true
end

-- Recordings -----------------------------------------------------------------------------------
-- One file per recording, next to the project that plays it. The project only names them
-- (shot.take.id); the index remembers which files exist so they can be emptied again.

--- Validate + write one recording of a project. Returns ok, reason, bytes, savedAt.
function Storage.SaveTake(id, takeId, rawJson)
    if not S.Id(id) or not S.Id(takeId) then return false, 'bad_id' end
    local entry = find(id)
    if not entry then return false, 'unknown_project' end
    if type(rawJson) ~= 'string' or #rawJson == 0 then return false, 'bad_payload' end
    if #rawJson > Config.Storage.MaxTakeBytes then return false, 'too_large' end
    local ok, decoded = pcall(json.decode, rawJson)
    if not ok or type(decoded) ~= 'table' then return false, 'bad_json' end
    local doc = S.Take(decoded)
    if not doc or doc.id ~= takeId then return false, 'bad_schema' end
    entry.takes = entry.takes or {}
    local known = false
    for _, t in ipairs(entry.takes) do known = known or t == takeId end
    if not known and #entry.takes >= Config.Take.MaxPerProject then return false, 'max_takes' end
    local enc = json.encode(doc)
    if #enc > Config.Storage.MaxTakeBytes then return false, 'too_large' end
    if not writeFile(takePath(id, takeId), enc) then return false, 'write_failed' end
    if not known then
        entry.takes[#entry.takes + 1] = takeId
        saveIndex()
    end
    return true, nil, #enc, os.time()
end

--- Raw JSON of one recording of a project, or nil.
function Storage.ReadTake(id, takeId)
    if not S.Id(id) or not S.Id(takeId) then return nil end
    local entry = find(id)
    if not entry then return nil end
    for _, t in ipairs(entry.takes or {}) do
        if t == takeId then
            local raw = LoadResourceFile(RES, takePath(id, takeId))
            if raw and raw ~= '' then return raw end
            return nil
        end
    end
    return nil
end

--- Empty the recordings no shot of the saved project plays any more. Called when the project is
--- opened: nobody has an undo step then that could bring one of them back.
function Storage.SweepTakes(id)
    local entry = find(id)
    if not entry or not entry.takes or #entry.takes == 0 then return end
    local raw = LoadResourceFile(RES, projectPath(id))
    local ok, decoded = pcall(json.decode, raw or '')
    if not ok or type(decoded) ~= 'table' or type(decoded.shots) ~= 'table' then return end
    local used = {}
    for _, sh in ipairs(decoded.shots) do
        local ref = type(sh) == 'table' and S.TakeRef(sh.take) or nil
        if ref then used[ref.id] = true end
    end
    local keep = {}
    for _, takeId in ipairs(entry.takes) do
        if used[takeId] then keep[#keep + 1] = takeId else writeFile(takePath(id, takeId), '') end
    end
    if #keep ~= #entry.takes then
        entry.takes = keep
        saveIndex()
    end
end

-- Checked at start, so a server that cannot save says so at boot and not after a scene is built.
-- Writing nothing to the KEEP file leaves it as it is.
writeFile('data/projects/KEEP', '')
writeFile('data/takes/KEEP', '')
