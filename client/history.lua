-- Undo / redo of project edits. The whole document is small, so a step is a copy of it.
-- A step is a burst of edits: when nothing has changed for Config.History.IdleMs, what the project
-- looked like before the burst goes on the undo stack. A gizmo or mouse-placing session counts
-- as one burst however long it takes.
Cine.History = {}
local H = Cine.History

local undo, redo = {}, {}
local base = nil        -- the project as of the last finished step
local seenRev = 0       -- Cine.Store.rev that `base` belongs to
local dirtyAt = nil     -- game timer of the last change that is not a step yet

local function snap()
    local St = Cine.Store
    St.LayoutSync()     -- the live staging is written to its slot, so the copy is complete
    return { doc = St.Deep(St.project) }
end

local function push(stack, s)
    stack[#stack + 1] = s
    if #stack > Config.History.Max then table.remove(stack, 1) end
end

local function busy()
    return Cine.Gizmo.active or Cine.Placer.active or Cine.Motion.pickId ~= nil
end

--- The burst that is still open becomes a step.
local function commit()
    dirtyAt = nil
    if base then push(undo, base) end
    redo = {}
    base = snap()
end

--- A project was opened or closed: nothing to undo yet.
function H.Reset()
    undo, redo = {}, {}
    dirtyAt = nil
    base = Cine.Store.project and snap() or nil
    seenRev = Cine.Store.rev
end

--- How many steps there are: undo, redo (for the buttons).
function H.Counts()
    return #undo + (dirtyAt and 1 or 0), #redo
end

--- Per frame while a session runs.
function H.Tick(now)
    local St = Cine.Store
    if not St.project then return end
    if St.rev ~= seenRev then
        seenRev = St.rev
        dirtyAt = now
    end
    if dirtyAt and now - dirtyAt >= Config.History.IdleMs and not busy() then commit() end
end

local function restore(s)
    local St = Cine.Store
    -- the stored copy itself stays untouched; the shot on screen stays the one on screen
    local ok = St.Restore(St.Deep(s.doc), St.shotId)
    seenRev = St.rev                                   -- putting a step back is not a new edit
    dirtyAt = nil
    return ok
end

function H.Undo()
    if not Cine.Store.project then return false end
    if dirtyAt then commit() end
    local s = table.remove(undo)
    if not s then return false end
    push(redo, base)
    base = s
    return restore(s)
end

function H.Redo()
    if not Cine.Store.project or dirtyAt then return false end   -- a new edit ends the redo line
    local s = table.remove(redo)
    if not s then return false end
    push(undo, base)
    base = s
    return restore(s)
end
