-- A remote request whose sender could not be resolved arrived with
-- userId == nil, and the registry read nil as "the local host": admin rights, no farm.
--
-- NetworkSync hands the action handler userId = nil in two cases (NetworkSync.lua, _applyAction):
-- the local host calling requestAction (connection nil), and a remote connection for which
-- userManager:getUserByConnection finds no user (UserManager.lua:73-80: a connection that is joining
-- or has just left). The registry action is registered adminOnly = false (its own two gates decide),
-- so NetworkSync does not refuse the second case. _applyInvoke passed nil straight to evaluate(),
-- whose nil branch is the host: an administrative control then ran for a stranger.
--
-- These rows go through the registry's real entries: the action NetworkSync calls (the onAction the
-- registry registers in bindNetwork) for a remote request, and invoke() for the host's own call.
--
--!load: src/AdminControlRegistry.lua

SHLogger = { info=function() end, warning=function() end, error=function() end, debug=function() end }
FarmManager = { SPECTATOR_FARM_ID = 0 }

local usersById = {
  [10] = { getIsMasterUser = function() return true  end },  -- admin, farm 1
  [11] = { getIsMasterUser = function() return false end },  -- member, farm 1
}
local farmsByUser = { [10] = { farmId = 1 }, [11] = { farmId = 1 } }

local isServer = true
g_currentMission = {
  getIsServer = function() return isServer end,
  userManager = { getUserByUserId = function(_self, id) return usersById[id] end },
}
g_farmManager = { getFarmByUserId = function(_self, id) return farmsByUser[id] end }

local mockHub = {
  getValue = function() return false end,
  registerModule = function() return true end,
  setValue = function() end,
}

-- A NetworkSync stand-in that behaves like the real one where it matters here:
-- registerAction keeps the handler; requestAction on a host calls it at once with userId nil
-- (NetworkSync.lua requestAction -> _applyAction(actionId, args, nil)).
local handlers = {}
local fakeNetworkSync = {
  registerAction = function(_self, id, spec) handlers[id] = spec.onAction; return true end,
  requestAction  = function(_self, id, args)
    if isServer and handlers[id] ~= nil then handlers[id](nil, args) end
    return true
  end,
}
g_currentMission.networkSync = fakeNetworkSync

local reg = AdminControlRegistry.new(mockHub)
local ran = { admin = 0, recover = 0, global = 0 }
reg:register("FS25_Test", {
  { id = "admin_farm", kind = "administrative", scope = "farm", label = "a", invocation = function() ran.admin = ran.admin + 1 end },
  { id = "admin_global", kind = "administrative", scope = "global", label = "g", invocation = function() ran.global = ran.global + 1 end },
  { id = "recover_farm", kind = "recovery", scope = "farm", label = "r", invocation = function() ran.recover = ran.recover + 1 end },
})
reg:bindNetwork()
local onAction = handlers[AdminControlRegistry.ACTION_ID]
T.eq("the registry registered its action", type(onAction), "function")

local function args(controlId) return { "FS25_Test", controlId, "none", 0, 0 } end
-- How many times control `key` ran while fn executed (rows stay independent of each other).
local function delta(key, fn)
  local before = ran[key]
  fn()
  return ran[key] - before
end

-- Remote request, sender unresolved (userId nil): refused for every control.
T.eq("unresolved sender: administrative farm control does not run", delta("admin", function() onAction(nil, args("admin_farm")) end), 0)
T.eq("unresolved sender: administrative global control does not run", delta("global", function() onAction(nil, args("admin_global")) end), 0)
T.eq("unresolved sender: recovery control does not run (no own farm to bound it to)", delta("recover", function() onAction(nil, args("recover_farm")) end), 0)

-- Remote requests from resolved users keep their own gates.
T.eq("member: administrative control still refused", delta("admin", function() onAction(11, args("admin_farm")) end), 0)
T.eq("member: recovery control runs", delta("recover", function() onAction(11, args("recover_farm")) end), 1)
T.eq("admin: global administrative control runs", delta("global", function() onAction(10, args("admin_global")) end), 1)
T.eq("admin: farm administrative control runs", delta("admin", function() onAction(10, args("admin_farm")) end), 1)

-- The host's own call still runs with admin rights (it reaches the handler as userId nil too).
T.eq("host invoke: global administrative control runs", delta("global", function() reg:invoke("FS25_Test", "admin_global", nil, nil) end), 1)
T.eq("host invoke: farm administrative control runs", delta("admin", function() reg:invoke("FS25_Test", "admin_farm", nil, nil) end), 1)
T.eq("host invoke: recovery control runs", delta("recover", function() reg:invoke("FS25_Test", "recover_farm", nil, nil) end), 1)

-- The host marker does not stay set: a remote unresolved request right after a host call is refused.
T.eq("after a host invoke an unresolved sender is still refused", delta("global", function() onAction(nil, args("admin_global")) end), 0)

-- A request that reaches the handler while the host's own control is still running is not the host.
do
  local inner, outer = 0, 0
  local re = AdminControlRegistry.new(mockHub)
  local reH = {}
  re:register("FS25_Re", {
    { id = "outer", kind = "administrative", scope = "global", label = "o", invocation = function()
        outer = outer + 1
        reH[AdminControlRegistry.ACTION_ID](nil, { "FS25_Re", "inner", "none", 0, 0 })
      end },
    { id = "inner", kind = "administrative", scope = "global", label = "i", invocation = function() inner = inner + 1 end },
  })
  g_currentMission.networkSync = {
    registerAction = function(_s, id, spec) reH[id] = spec.onAction; return true end,
    requestAction = function(_s, id, a) reH[id](nil, a) end,
  }
  re:bindNetwork()
  re:invoke("FS25_Re", "outer", nil, nil)
  T.eq("the host's own control runs", outer, 1)
  T.eq("an unresolved request made during the host's control is refused", inner, 0)
  g_currentMission.networkSync = fakeNetworkSync
end

-- The marker is cleared when the host's call raises.
do
  local boom = AdminControlRegistry.new(mockHub)
  local bad = 0
  boom:register("FS25_Boom", {
    { id = "x", kind = "administrative", scope = "global", label = "x", invocation = function() bad = bad + 1 end },
  })
  local hb = {}
  g_currentMission.networkSync = {
    registerAction = function(_s, id, spec) hb[id] = spec.onAction; return true end,
    requestAction = function() error("send failed") end,
  }
  boom:bindNetwork()
  local raised = not pcall(function() boom:invoke("FS25_Boom", "x", nil, nil) end)
  T.eq("a failing send still raises to the caller", raised, true)
  hb[AdminControlRegistry.ACTION_ID](nil, { "FS25_Boom", "x", "none", 0, 0 })
  T.eq("a raising host call does not leave the host marker set", bad, 0)
  g_currentMission.networkSync = fakeNetworkSync
end

-- No NetworkSync: the server's own invoke() still applies (single player without the sync mod).
do
  local solo = AdminControlRegistry.new(mockHub)
  local n = 0
  solo:register("FS25_Solo", {
    { id = "x", kind = "administrative", scope = "global", label = "x", invocation = function() n = n + 1 end },
  })
  g_currentMission.networkSync = nil
  g_networkSync = nil
  solo:invoke("FS25_Solo", "x", nil, nil)
  T.eq("no NetworkSync: host invoke runs the control", n, 1)
  solo:_applyInvoke({ "FS25_Solo", "x", "none", 0, 0 }, nil)
  T.eq("no NetworkSync: a bare unresolved call is refused", n, 1)
  g_currentMission.networkSync = fakeNetworkSync
end

-- A client never applies a request (server only).
isServer = false
T.eq("client: nothing runs", delta("global", function()
  reg:invoke("FS25_Test", "admin_global", nil, nil)
  onAction(10, args("admin_global"))
end), 0)
isServer = true
