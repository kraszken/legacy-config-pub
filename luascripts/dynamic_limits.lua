-- dynamic_limits.lua
-- Dynamiczne limity klas i Rifle Grenade w zależności od liczby ludzi.
--
-- Liczeni są wyłącznie ludzie na drużynach Axis/Allies (bez botów Omni-Bota
-- i bez widowców).
--
-- Progi:
--   < 10 ludzi:  0 Soldierów, 1 Field Ops, 0 Rifle Grenade/K43/Garand na drużynę
--   10-19 ludzi: 1 Soldier,   2 Field Ops, 1 Rifle Grenade/K43/Garand na drużynę
--   >= 20 ludzi: 1 Soldier,   2 Field Ops, 2 Rifle Grenade/K43/Garand na drużynę
--
-- Skrypt NIE wybiera graczom MP40/Thompsona ani nie przestawia ich na Medica.
-- Nieprawidłowy wybór klasy/broni jest odrzucany, a gracz zachowuje poprzedni.
-- Gracz, który w chwili spadku progu ma już niedozwoloną klasę/broń, jest
-- przenoszony na spectatora z komunikatem i musi wybrać dozwoloną klasę.
-- Po starcie mapy skrypt czeka STARTUP_DELAY_MS, zanim zacznie działać
-- (podobnie jak conexec.lua ze swoim opóźnieniem startowym).

local CFG = {
    CHECK_MS         = 1000,
    STARTUP_DELAY_MS = 10000,
    COUNT_SPECTATORS = false,
    ANNOUNCE         = true, -- broadcast/chat information to players
    DEBUG            = true,
}

local CLASS_SOLDIER  = 0
local CLASS_MEDIC    = 1
local CLASS_ENGINEER = 2
local CLASS_FIELDOPS = 3

local TEAM_AXIS      = 1
local TEAM_ALLIES    = 2
local TEAM_SPECTATOR = 3
local CON_CONNECTED  = 2

-- Weapon IDs from ET Legacy bg_public.h
local WP_KAR98 = 23  -- Engineer K43 (Axis)
local WP_CARBINE = 24 -- Engineer M1 Garand (Allies)

local isBot       = {}
local notified    = {}
local activeTier  = nil
local activePolicy = nil
local lastCheck   = 0
local started     = false
local startLevelTime = nil

local function log(message)
    if CFG.DEBUG then
        et.G_Print("[dynamic_limits] " .. message .. "\n")
    end
end

local function isBotSlot(clientNum)
    local tracked = isBot[clientNum]
    if tracked ~= nil then
        return tracked
    end
    -- Fallback for bots already connected before this Lua module was loaded.
    local userinfo = et.trap_GetUserinfo(clientNum) or ""
    local guid = et.Info_ValueForKey(userinfo, "cl_guid") or ""
    return string.find(string.upper(guid), "OMNIBOT", 1, true) ~= nil
end

local function humanTeam(clientNum)
    local connected = tonumber(et.gentity_get(clientNum, "pers.connected"))
    if connected ~= CON_CONNECTED or isBotSlot(clientNum) then
        return nil
    end
    local team = tonumber(et.gentity_get(clientNum, "sess.sessionTeam"))
    if team == TEAM_AXIS or team == TEAM_ALLIES then
        return team
    end
    if CFG.COUNT_SPECTATORS and team == TEAM_SPECTATOR then
        return team
    end
    return nil
end

local function countHumans()
    local maxClients = tonumber(et.trap_Cvar_Get("sv_maxclients")) or 0
    local count = 0

    for clientNum = 0, maxClients - 1 do
        if humanTeam(clientNum) then
            count = count + 1
        end
    end

    return count
end

local function setCvar(name, value)
    et.trap_Cvar_Set(name, tostring(value))
end

local function policyFor(count)
    if count >= 20 then
        return { tier = "20+", soldiers = 1, fieldops = 2, riflegrenades = 2 }
    elseif count >= 10 then
        return { tier = "10-19", soldiers = 1, fieldops = 2, riflegrenades = 1 }
    else
        return { tier = "<10", soldiers = 0, fieldops = 1, riflegrenades = 0 }
    end
end

local function applyPolicy(policy)
    setCvar("team_maxSoldiers", policy.soldiers)
    setCvar("team_maxFieldops", policy.fieldops)
    setCvar("team_maxRiflegrenades", policy.riflegrenades)
    setCvar("team_riflegrenades", policy.riflegrenades)
end

-- Latched values describe what the player will spawn as / has selected.
-- These are the fields the engine itself uses for class and weapon limits.
local function latchClass(clientNum)
    return tonumber(et.gentity_get(clientNum, "sess.latchPlayerType"))
        or tonumber(et.gentity_get(clientNum, "sess.playerType"))
        or CLASS_SOLDIER
end

local function latchWeapon(clientNum)
    return tonumber(et.gentity_get(clientNum, "sess.latchPlayerWeapon"))
        or tonumber(et.gentity_get(clientNum, "sess.playerWeapon"))
        or 0
end

local function isRifleLoadout(clientNum)
    local weapon = latchWeapon(clientNum)
    if weapon == WP_KAR98 or weapon == WP_CARBINE then
        return true
    end
    -- Also catch a player currently holding a rifle grenade.
    local current = tonumber(et.gentity_get(clientNum, "ps.weapon")) or 0
    return current == 37 or current == 38 -- WP_GPG40 / WP_M7
end

local function sendMessage(clientNum, message)
    et.trap_SendServerCommand(clientNum, string.format('cp "^1[dynamic_limits]^7 %s"', message))
end

local function sendChat(clientNum, message)
    et.trap_SendServerCommand(clientNum, string.format('chat "^7%s"', message))
end

local function announce(message)
    if CFG.ANNOUNCE then
        sendChat(-1, "^7[dynamic_limits] " .. message)
    end
end

local function limitsSummary(policy)
    if policy.tier == "<10" then
        return "Under 10 human players: Soldier OFF, K43/M1 Garand OFF, Field Ops max 1 per team."
    elseif policy.tier == "10-19" then
        return "10-19 human players: Soldier 1, K43/M1 Garand 1, Field Ops 2 per team."
    end
    return "20+ human players: Soldier 1, K43/M1 Garand 2, Field Ops 2 per team."
end

local function rifleMessage(policy)
    if policy.riflegrenades == 0 then
        return "K43/M1 Garand is disabled at the current player count. Choose another class or weapon."
    end
    return string.format("K43/M1 Garand limit reached for your team (max %d). Choose another weapon.",
        policy.riflegrenades)
end

local function moveToSpectator(clientNum, reason)
    et.gentity_set(clientNum, "sess.sessionTeam", TEAM_SPECTATOR)
    sendMessage(clientNum, reason)
end

-- Remove players who already are (or whose latched next spawn is) over a limit.
-- We never assign them another playable class: they go to spectator and must
-- choose a permitted class/weapon themselves.
local function enforcePolicy(policy)
    local maxClients = tonumber(et.trap_Cvar_Get("sv_maxclients")) or 0
    local counts = {
        [TEAM_AXIS]   = { soldiers = 0, fieldops = 0, rifles = 0 },
        [TEAM_ALLIES] = { soldiers = 0, fieldops = 0, rifles = 0 },
    }

    for clientNum = 0, maxClients - 1 do
        local team = humanTeam(clientNum)
        if team then
            local cls = latchClass(clientNum)
            local reason = nil

            if cls == CLASS_SOLDIER then
                if counts[team].soldiers >= policy.soldiers then
                    if policy.soldiers == 0 then
                        reason = "Soldier is disabled at the current player count. Choose another class."
                    else
                        reason = "Soldier limit reached for your team. Choose another class."
                    end
                else
                    counts[team].soldiers = counts[team].soldiers + 1
                end
            elseif cls == CLASS_FIELDOPS then
                if counts[team].fieldops >= policy.fieldops then
                    reason = string.format("Field Ops limit reached for your team (max %d). Choose another class.",
                        policy.fieldops)
                else
                    counts[team].fieldops = counts[team].fieldops + 1
                end
            elseif isRifleLoadout(clientNum) then
                if counts[team].rifles >= policy.riflegrenades then
                    reason = rifleMessage(policy)
                else
                    counts[team].rifles = counts[team].rifles + 1
                end
            end

            if reason then
                moveToSpectator(clientNum, reason)
                log(string.format("moved client %d to spectators: %s", clientNum, reason))
            end
        end
    end
end

local function refreshLimits(force)
    local now = et.trap_Milliseconds()
    if not force and (now - lastCheck) < CFG.CHECK_MS then
        return
    end
    lastCheck = now

    local count = countHumans()
    local policy = policyFor(count)

    if policy.tier ~= activeTier then
        local previousTier = activeTier
        activeTier = policy.tier
        activePolicy = policy
        applyPolicy(policy)
        log(string.format(
            "players=%d threshold=%s -> soldiers:%d fieldops:%d riflegrenades:%d per team",
            count, policy.tier, policy.soldiers, policy.fieldops, policy.riflegrenades))
        if previousTier ~= nil then
            -- Broadcast to all clients when we cross a threshold.
            if policy.tier == "<10" then
                announce("^1Limits changed:^7 under 10 human players - Soldier OFF, K43/M1 Garand OFF, Field Ops max 1 per team.")
            elseif policy.tier == "10-19" then
                announce("^2Limits changed:^7 10-19 human players - Soldier 1, K43/M1 Garand 1, Field Ops 2 per team.")
            else
                announce("^2Limits changed:^7 20+ human players - Soldier 1, K43/M1 Garand 2, Field Ops 2 per team.")
            end
        else
            -- First application after the startup delay.
            announce(limitsSummary(policy))
        end
    else
        activePolicy = policy
    end

    enforcePolicy(policy)
end

local function teamFromArg(value)
    local s = string.lower(value or "")
    if s == "red" or s == "r" or s == "axis" then
        return TEAM_AXIS
    elseif s == "blue" or s == "b" or s == "allies" then
        return TEAM_ALLIES
    elseif s == "spectator" or s == "s" then
        return TEAM_SPECTATOR
    end
    return nil
end

local function countRifleLoadouts(team, excludeClient)
    local maxClients = tonumber(et.trap_Cvar_Get("sv_maxclients")) or 0
    local count = 0
    for clientNum = 0, maxClients - 1 do
        if clientNum ~= excludeClient and humanTeam(clientNum) == team and isRifleLoadout(clientNum) then
            count = count + 1
        end
    end
    return count
end

-- Intercept only the Engineer K43/Garand selection. Soldier and Field Ops
-- limits already are rejected by the engine's class-limit check, which keeps
-- the player's previous class. The engine's weapon-limit check can fall back
-- to the default SMG, so this explicit rejection prevents that fallback.
function et_ClientCommand(clientNum, command)
    local cmd = string.lower(command or "")
    if cmd ~= "team" and cmd ~= "class" then
        return 0
    end
    if not started then
        return 0
    end

    refreshLimits(true)
    local policy = activePolicy
    if not policy then
        return 0
    end

    local requestedTeam = teamFromArg(et.trap_Argv(1))
    if requestedTeam == nil then
        local current = tonumber(et.gentity_get(clientNum, "sess.sessionTeam"))
        if current == TEAM_AXIS or current == TEAM_ALLIES then
            requestedTeam = current
        end
    end
    if requestedTeam == TEAM_SPECTATOR then
        return 0
    end

    local requestedClass = tonumber(et.trap_Argv(2))
    local requestedWeapon = tonumber(et.trap_Argv(3))
    if requestedClass == nil then
        requestedClass = latchClass(clientNum)
    end
    if requestedWeapon == nil then
        requestedWeapon = latchWeapon(clientNum)
    end

    if requestedClass == CLASS_ENGINEER
        and (requestedWeapon == WP_KAR98 or requestedWeapon == WP_CARBINE) then
        local maxRifles = policy.riflegrenades or 0
        local targetTeam = requestedTeam
        local countAtLimit

        if maxRifles == 0 then
            countAtLimit = true
        elseif targetTeam then
            countAtLimit = countRifleLoadouts(targetTeam, clientNum) >= maxRifles
        else
            countAtLimit = false
        end

        if countAtLimit then
            sendMessage(clientNum, rifleMessage(policy))
            return 1
        end
    end

    return 0
end

function et_InitGame(levelTime, randomSeed, restartMap)
    activeTier = nil
    activePolicy = nil
    lastCheck = 0
    started = false
    startLevelTime = nil
    isBot = {}
    notified = {}
end

function et_RunFrame(levelTime)
    if not started then
        if startLevelTime == nil then
            startLevelTime = levelTime
        end
        if (levelTime - startLevelTime) < CFG.STARTUP_DELAY_MS then
            return
        end
        started = true
        lastCheck = 0
        log(string.format("startup delay %d ms elapsed; enabling limits", CFG.STARTUP_DELAY_MS))
    end
    refreshLimits(false)
end

function et_ClientConnect(clientNum, firstTime, botFlag)
    isBot[clientNum] = (botFlag == 1)
    lastCheck = 0
end

function et_ClientDisconnect(clientNum)
    isBot[clientNum] = nil
    notified[clientNum] = nil
    lastCheck = 0
end

function et_ClientUserinfoChanged(clientNum)
    -- Team/class/limbo changes affect the human count and the selected loadout.
    lastCheck = 0
    if not started then
        return
    end
    if humanTeam(clientNum) and not notified[clientNum] then
        local policy = activePolicy or policyFor(countHumans())
        notified[clientNum] = true
        if CFG.ANNOUNCE then
            sendChat(clientNum, "^7[dynamic_limits] " .. limitsSummary(policy))
        end
    end
end

return {
    config = CFG,
    countHumans = countHumans,
    policyFor = policyFor,
}
