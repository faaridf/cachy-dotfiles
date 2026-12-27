-- Locked-screen DPMS fallback for Noctalia; caffeine stays untouched.
local locked = false
local idle = false
local watch = nil
local generation = 0
local statusPending = false
local powerPending = false
local powerUncertain = false
local ownsOff = false
local wantOff = false
local timeout = nil

-- A shared lock and latest desired state make cleanup win over old subprocesses,
-- even when the VM is destroyed before an outstanding off command finishes.
local dataDir = assert(noctalia.pluginDataDir())
local desiredFile = dataDir .. "/power-desired"
local powerCommand = {
    "flock", "--exclusive", dataDir .. "/power.lock", "/bin/sh", "-c",
    'IFS= read -r state < "$1" || exit 1; case "$state" in off|on) exec noctalia msg "dpms-$state";; *) exit 1;; esac',
    "locked-screen-off", desiredFile,
}

local function publishPower(off)
    local temporary = desiredFile .. ".tmp"
    local ok, err = noctalia.writeFile(temporary, off and "off\n" or "on\n")
    if not ok then
        noctalia.log("locked-screen-off: could not write desired power state: " .. tostring(err))
        return false
    end
    ok, err = noctalia.renameFile(temporary, desiredFile)
    if not ok then
        noctalia.log("locked-screen-off: could not publish desired power state: " .. tostring(err))
    end
    return ok
end

local function log(message)
    noctalia.log("locked-screen-off: " .. message)
end

-- Serialize power commands so activity during a pending off always ends in on.
local pumpPower
pumpPower = function()
    if powerPending or (wantOff == ownsOff and not powerUncertain) then return end
    local target = wantOff
    local previous = ownsOff
    if not publishPower(target) then return end
    ownsOff = target
    powerPending = true
    local accepted = noctalia.runAsync(
        powerCommand,
        function(result)
            powerPending = false
            if result.exitCode ~= 0 then
                -- An error can arrive after the command already changed the screens.
                -- Remember the uncertainty and retry the desired state next poll.
                powerUncertain = true
                log("power command failed: " .. tostring(result.stderr))
                return
            end
            powerUncertain = false
            log(target and "monitors off" or "monitors on")
            pumpPower()
        end
    )
    if not accepted then
        powerPending = false
        ownsOff = previous
        log("could not launch power command")
    end
end

local function wake()
    wantOff = false
    pumpPower()
end

local function clearWatch()
    generation = generation + 1
    if watch ~= nil then noctalia.idle.unwatch(watch) end
    watch = nil
    idle = false
end

local checkSession
local function arm()
    clearWatch()
    if not locked or timeout == nil then return end
    local token = generation
    watch = noctalia.idle.watch(timeout, function(isIdle)
        if token ~= generation then return end
        idle = isIdle
        if isIdle then
            checkSession() -- Re-check lock state before every screen-off.
        else
            wake()
        end
    end, { ignoreInhibitors = true })
    log("armed for " .. tostring(timeout) .. "s while locked")
end

local function setLocked(value)
    if not value then wake() end
    if value == locked then return end
    locked = value
    arm()
end

checkSession = function()
    if statusPending then return end
    statusPending = true
    local accepted = noctalia.runAsync({ "noctalia", "msg", "status" }, function(result)
        statusPending = false
        if result.exitCode ~= 0 then
            setLocked(false)
            return
        end
        local ok, snapshot = pcall(noctalia.json.decode, result.stdout)
        if not ok or type(snapshot) ~= "table" or type(snapshot.locked) ~= "boolean" then
            setLocked(false)
            return
        end
        setLocked(snapshot.locked)
        if locked and idle and watch ~= nil then
            wantOff = true
        end
        pumpPower() -- Retry failed wake/off commands after a fresh status check.
    end)
    if not accepted then
        statusPending = false
        setLocked(false)
    end
end

function onConfigChanged()
    local behavior = noctalia.getSetting("idle.behavior.screen-off")
    local nextTimeout = nil
    if type(behavior) == "table" and behavior.enabled ~= false and behavior.action == "screen_off" then
        local seconds = tonumber(behavior.locked_timeout) or 0
        if seconds <= 0 then seconds = tonumber(behavior.timeout) or 0 end
        if seconds > 0 then nextTimeout = seconds end
    end
    if nextTimeout ~= timeout then
        timeout = nextTimeout
        wake()
        arm()
    end
end

function update()
    checkSession()
end

function onIpc(event)
    if event == "status" then
        log("locked=" .. tostring(locked) .. " idle=" .. tostring(idle)
            .. " timeout=" .. tostring(timeout) .. " ownsOff=" .. tostring(ownsOff))
    end
end

function onResume()
    -- Resume can light the displays without an input event; use a fresh timer.
    wake()
    arm()
    checkSession()
end

function onExit()
    clearWatch()
    -- Publish first so even an older worker that runs AFTER cleanup reads "on".
    local published = publishPower(false)
    if ownsOff or powerPending or powerUncertain then
        if published then
            noctalia.runAsync(powerCommand)
        else
            noctalia.runAsync({ "noctalia", "msg", "dpms-on" })
        end
    end
end

noctalia.setUpdateInterval(1000)
onConfigChanged()
checkSession()
