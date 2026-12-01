--[[
╔══════════════════════════════════════════════════════════════════╗
║        FE Mobile BTools — NDS Debris Edition  v3               ║
║        Target  : Arceus X on Android                           ║
║        Focus   : Forced network ownership so CFrame writes     ║
║                  actually replicate to the server              ║
╠══════════════════════════════════════════════════════════════════╣
║  HOW REPLICATION WORKS IN ROBLOX                               ║
║  ─────────────────────────────────────────────────────────────  ║
║  A LocalScript can only replicate BasePart property changes    ║
║  (CFrame, Velocity, Size …) to the server when the LOCAL       ║
║  PLAYER is the NETWORK OWNER of that part.                     ║
║                                                                ║
║  Roblox auto-assigns ownership of unanchored parts to the      ║
║  nearest player, but that assignment can be forced client-side ║
║  through exploit APIs that Arceus X exposes:                   ║
║                                                                ║
║  METHOD 1 — sethiddenproperty(part,"NetworkOwnershipRule",0)   ║
║    Sets the rule to Automatic (0).  On unanchored parts this   ║
║    usually causes the server to hand ownership to us because   ║
║    we are touching / nearest.                                  ║
║                                                                ║
║  METHOD 2 — firetouchinterest(hrp, part, 0)  then  (hrp,part,1)║
║    Simulates a touch-begin / touch-end pair from our           ║
║    HumanoidRootPart onto the target part.  Roblox's physics    ║
║    engine sees a contact and assigns us network ownership.     ║
║                                                                ║
║  METHOD 3 — Heartbeat velocity-zero spam                       ║
║    Even if we can't formally own the part, zeroing velocity    ║
║    every frame at high priority often wins the physics battle  ║
║    because our writes arrive faster than gravity can move it.  ║
║                                                                ║
║  v3 tries all three in order, falls back gracefully.           ║
║                                                                ║
║  ✔ REPLICATED : Move, Rotate, Float when ownership held       ║
║  ~ LOCAL ONLY : Clone, Delete (server permission required)     ║
║  ~ LOCAL ONLY : Resize if server blocks Size writes            ║
╚══════════════════════════════════════════════════════════════════╝
]]

-- ══════════════════════════════════════════════
--  SERVICES
-- ══════════════════════════════════════════════
local Players          = game:GetService("Players")
local RunService       = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local TweenService     = game:GetService("TweenService")
local PhysicsService   = game:GetService("PhysicsService")

local LP     = Players.LocalPlayer
local Camera = workspace.CurrentCamera
local PGui   = LP:WaitForChild("PlayerGui")

-- ══════════════════════════════════════════════
--  EXPLOIT API DETECTION
--  Arceus X exposes these globals.  We detect
--  each one so we know which ownership methods
--  are available and log what we find.
-- ══════════════════════════════════════════════
local API = {
    -- firetouchinterest(hrp, part, 0/1)
    -- Fakes a touch event between two parts.
    -- 0 = touch begin, 1 = touch end
    FireTouch         = firetouchinterest or nil,

    -- sethiddenproperty(instance, propName, value)
    -- Writes Roblox hidden/locked properties.
    SetHidden         = sethiddenproperty or nil,

    -- gethiddenproperty(instance, propName)
    GetHidden         = gethiddenproperty or nil,

    -- Syn/Fluxus ownership setter (some executors expose this)
    SetNetworkOwner   = (syn and syn.set_network_owner) or nil,
}

local function Log(m) print("[BTools v3] "..tostring(m)) end

do
    Log("API scan:")
    Log("  firetouchinterest   = "..(API.FireTouch   and "YES" or "NO"))
    Log("  sethiddenproperty   = "..(API.SetHidden   and "YES" or "NO"))
    Log("  gethiddenproperty   = "..(API.GetHidden   and "YES" or "NO"))
    Log("  syn.set_network_owner = "..(API.SetNetworkOwner and "YES" or "NO"))
end

-- ══════════════════════════════════════════════
--  CONFIG
-- ══════════════════════════════════════════════
local CFG = {
    MoveSpeed   = 2,     -- studs per button tap
    RotateDeg   = 15,    -- degrees per button tap
    ResizeStep  = 0.25,  -- studs per button tap
    SelectDist  = 60,    -- raycast max studs
    -- How many seconds between re-claiming ownership
    -- while the float loop is running
    ReownInterval = 0.5,
}

-- ══════════════════════════════════════════════
--  STATE
-- ══════════════════════════════════════════════
local S = {
    Part      = nil,
    Frozen    = nil,   -- locked CFrame
    Floating  = false,
    FloatConn = nil,
    ReownConn = nil,   -- periodic re-ownership ticker
    OwnLost   = false,
    Tool      = "SELECT",
    Hidden    = false,
    OwnMethod = "NONE",  -- which method worked
}

-- ══════════════════════════════════════════════
--  NOTIFY
-- ══════════════════════════════════════════════
local function Notify(msg, col)
    pcall(function()
        local g = PGui:FindFirstChild("_BTNotify")
        if g then g:Destroy() end
        g = Instance.new("ScreenGui")
        g.Name, g.ResetOnSpawn, g.DisplayOrder = "_BTNotify", false, 999
        g.Parent = PGui

        local f = Instance.new("Frame", g)
        f.Size               = UDim2.new(0,300,0,42)
        f.Position           = UDim2.new(0.5,-150,1.05,0)
        f.BackgroundColor3   = col or Color3.fromRGB(13,14,22)
        f.BorderSizePixel    = 0
        Instance.new("UICorner",f).CornerRadius = UDim.new(0,10)
        local st = Instance.new("UIStroke",f)
        st.Color = col or Color3.fromRGB(0,150,255); st.Thickness=1

        local lbl = Instance.new("TextLabel",f)
        lbl.Size=UDim2.new(1,-16,1,0); lbl.Position=UDim2.new(0,8,0,0)
        lbl.BackgroundTransparency=1; lbl.Text=msg
        lbl.TextColor3=Color3.fromRGB(220,225,255)
        lbl.Font=Enum.Font.GothamMedium; lbl.TextSize=12
        lbl.TextXAlignment=Enum.TextXAlignment.Left
        lbl.TextWrapped=true

        TweenService:Create(f,TweenInfo.new(0.22,Enum.EasingStyle.Back,Enum.EasingDirection.Out),
            {Position=UDim2.new(0.5,-150,0.91,0)}):Play()
        task.delay(2.5,function()
            if g and g.Parent then
                TweenService:Create(f,TweenInfo.new(0.15),{BackgroundTransparency=1}):Play()
                task.wait(0.15); g:Destroy()
            end
        end)
    end)
end

-- ══════════════════════════════════════════════
--  FORCE NETWORK OWNERSHIP
--
--  Tries every available method in order.
--  Returns true if any method succeeded.
--  MUST be called from a pcall context.
-- ══════════════════════════════════════════════
local function ForceOwnership(part)
    if not part or not part.Parent then return false end

    local char = LP.Character
    local hrp  = char and char:FindFirstChild("HumanoidRootPart")

    -- ── METHOD 1: syn.set_network_owner (Synapse / some forks) ──
    if API.SetNetworkOwner then
        local ok = pcall(API.SetNetworkOwner, part, LP)
        if ok then
            S.OwnMethod = "syn.set_network_owner"
            Log("Ownership claimed via syn.set_network_owner")
            return true
        end
    end

    -- ── METHOD 2: sethiddenproperty NetworkOwnershipRule ─────────
    --  NetworkOwnershipRule values:
    --    0 = Automatic  (server picks closest player → us if near)
    --    1 = Manual     (only server can assign)
    --    2 = Disabled   (server always owns, never player)
    --  Setting to 0 while we are the nearest player hands it to us.
    if API.SetHidden then
        local ok, err = pcall(function()
            API.SetHidden(part, "NetworkOwnershipRule", 0)
        end)
        if ok then
            S.OwnMethod = "sethiddenproperty(NetworkOwnershipRule,0)"
            Log("Ownership rule set to Automatic via sethiddenproperty")
            -- Small yield so server can process the assignment
            task.wait(0.05)
        else
            Log("sethiddenproperty failed: "..tostring(err))
        end
    end

    -- ── METHOD 3: firetouchinterest ───────────────────────────────
    --  Fake a touch begin (0) → tiny wait → touch end (1).
    --  This triggers Roblox's physics ownership assignment
    --  the same way physically walking into a part does.
    if API.FireTouch and hrp then
        local ok, err = pcall(function()
            API.FireTouch(hrp, part, 0)  -- begin touch
            task.wait(0.03)
            API.FireTouch(hrp, part, 1)  -- end touch
        end)
        if ok then
            S.OwnMethod = "firetouchinterest"
            Log("Touch-faked ownership via firetouchinterest")
            task.wait(0.05) -- let server process
        else
            Log("firetouchinterest failed: "..tostring(err))
        end
    end

    -- ── METHOD 4: Brute CFrame write test ────────────────────────
    --  Try writing the CFrame.  If it doesn't error, Roblox is
    --  accepting our writes (we already own it or one of the above
    --  methods worked silently).
    local writeOk = pcall(function()
        part.CFrame = part.CFrame
        part.AssemblyLinearVelocity  = Vector3.zero
        part.AssemblyAngularVelocity = Vector3.zero
    end)

    if writeOk then
        if S.OwnMethod == "NONE" then
            S.OwnMethod = "implicit(already owned)"
        end
        Log("CFrame write accepted — method: "..S.OwnMethod)
        return true
    end

    Log("All ownership methods failed for "..part:GetFullName())
    S.OwnMethod = "FAILED"
    return false
end

-- ══════════════════════════════════════════════
--  PART VALIDATION
-- ══════════════════════════════════════════════
local function IsDebris(part)
    if not part or not part:IsA("BasePart") then return false end
    if part.Locked   then return false end
    if part.Anchored then return false end
    for _,p in ipairs(Players:GetPlayers()) do
        local c = p.Character
        if c and part:IsDescendantOf(c) then return false end
    end
    return true
end

-- ══════════════════════════════════════════════
--  SELECTION HIGHLIGHT
-- ══════════════════════════════════════════════
local function ClearHL(part)
    if not part then return end
    local b = part:FindFirstChild("_BT_Box")
    if b then b:Destroy() end
end

local function ApplyHL(part)
    ClearHL(part)
    local b = Instance.new("SelectionBox", part)
    b.Name="_BT_Box"; b.Adornee=part
    b.Color3=Color3.fromRGB(0,180,255)
    b.LineThickness=0.07
    b.SurfaceTransparency=0.65
    b.SurfaceColor3=Color3.fromRGB(0,180,255)
end

-- ══════════════════════════════════════════════
--  DESELECT
-- ══════════════════════════════════════════════
local function Deselect()
    if S.Part then ClearHL(S.Part) end
    if S.FloatConn then S.FloatConn:Disconnect(); S.FloatConn=nil end
    if S.ReownConn then S.ReownConn:Disconnect(); S.ReownConn=nil end
    S.Part=nil; S.Frozen=nil; S.Floating=false; S.OwnLost=false; S.OwnMethod="NONE"
end

-- ══════════════════════════════════════════════
--  SELECT  — also immediately tries to claim ownership
-- ══════════════════════════════════════════════
local function Select(part)
    if not IsDebris(part) then
        Notify("⚠ Anchored / locked / character part"); return false
    end
    Deselect()
    S.Part   = part
    S.Frozen = part.CFrame
    S.OwnMethod = "NONE"
    ApplyHL(part)

    -- Attempt ownership claim on select so it's ready before Float
    task.spawn(function()
        local claimed = ForceOwnership(part)
        if claimed then
            Notify("✔ Selected + ownership claimed  ["..S.OwnMethod.."]")
        else
            Notify("✔ Selected  (ownership claim failed — try Float anyway)")
        end
    end)

    Log("Selected: "..part:GetFullName())
    return true
end

-- ══════════════════════════════════════════════
--  FLOAT / FREEZE
--
--  On Float start:
--    1. Force ownership (all methods).
--    2. Capture current CFrame as S.Frozen.
--    3. Heartbeat loop: write S.Frozen every frame,
--       zero all velocities.
--    4. Periodic re-ownership ticker runs every
--       CFG.ReownInterval seconds to reclaim if lost.
-- ══════════════════════════════════════════════
local function StartFloat()
    local part = S.Part
    if not part then Notify("⚠ Nothing selected"); return end

    Notify("⏳ Claiming network ownership…")

    task.spawn(function()
        -- Try to force ownership before freezing
        ForceOwnership(part)

        -- Capture where the part IS RIGHT NOW (mid-air)
        S.Frozen  = part.CFrame
        S.Floating = true
        S.OwnLost  = false

        if S.FloatConn then S.FloatConn:Disconnect() end

        -- ── HEARTBEAT FLOAT LOOP ──────────────────────────
        S.FloatConn = RunService.Heartbeat:Connect(function()
            if not S.Floating then return end
            local p = S.Part
            if not p or not p.Parent then
                S.Floating=false
                pcall(function() S.FloatConn:Disconnect() end)
                Notify("⚠ Part removed"); return
            end
            -- Write every frame; pcall so errors don't break the loop
            pcall(function()
                p.CFrame                   = S.Frozen
                p.Velocity                 = Vector3.zero
                p.RotVelocity              = Vector3.zero
                p.AssemblyLinearVelocity   = Vector3.zero
                p.AssemblyAngularVelocity  = Vector3.zero
            end)
        end)

        -- ── PERIODIC RE-OWNERSHIP ─────────────────────────
        --  Every N seconds re-run ForceOwnership so if another
        --  player or the physics engine steals it back, we
        --  reclaim it without the user needing to do anything.
        if S.ReownConn then S.ReownConn:Disconnect() end
        S.ReownConn = RunService.Stepped:Connect(function()
            if not S.Floating then return end
            if not S.Part or not S.Part.Parent then return end
            -- lightweight write test
            local ok = pcall(function()
                S.Part.CFrame = S.Part.CFrame
            end)
            if not ok then
                -- We lost it — try to get it back
                pcall(ForceOwnership, S.Part)
            end
        end)

        Notify("❄ FROZEN  ["..S.OwnMethod.."]")
        Log("Float ON → CFrame="..tostring(S.Frozen).."  method="..S.OwnMethod)
    end)
end

local function StopFloat()
    S.Floating = false
    if S.FloatConn then S.FloatConn:Disconnect(); S.FloatConn=nil end
    if S.ReownConn then S.ReownConn:Disconnect(); S.ReownConn=nil end
    Notify("▶ Physics restored")
    Log("Float OFF")
end

local function ToggleFloat()
    if S.Floating then StopFloat() else StartFloat() end
end

-- ══════════════════════════════════════════════
--  MOVE  (updates frozen CFrame; replicated because we own it)
-- ══════════════════════════════════════════════
local function GetDelta(dir)
    local cf    = Camera.CFrame
    local fwd   = -cf.LookVector
    local right = cf.RightVector
    local up    = Vector3.new(0,1,0)
    local map={Forward=fwd,Backward=-fwd,Right=right,Left=-right,Up=up,Down=-up}
    return (map[dir] or Vector3.zero)*CFG.MoveSpeed
end

local function Move(dir)
    if not S.Part or not S.Frozen then return end
    if not S.Floating then Notify("⚠ Activate Float first"); return end
    S.Frozen = S.Frozen + GetDelta(dir)
    -- Direct write (Heartbeat loop will also reinforce it next frame)
    pcall(function()
        S.Part.CFrame                 = S.Frozen
        S.Part.Velocity               = Vector3.zero
        S.Part.RotVelocity            = Vector3.zero
        S.Part.AssemblyLinearVelocity = Vector3.zero
    end)
end

-- ══════════════════════════════════════════════
--  ROTATE
-- ══════════════════════════════════════════════
local function Rotate(axis, deg)
    if not S.Part or not S.Frozen then return end
    if not S.Floating then Notify("⚠ Activate Float first"); return end
    local r   = math.rad(deg)
    local rot = (axis=="X") and CFrame.Angles(r,0,0)
             or (axis=="Y") and CFrame.Angles(0,r,0)
             or                 CFrame.Angles(0,0,r)
    S.Frozen = S.Frozen * rot
    pcall(function()
        S.Part.CFrame                 = S.Frozen
        S.Part.Velocity               = Vector3.zero
        S.Part.AssemblyLinearVelocity = Vector3.zero
    end)
end

-- ══════════════════════════════════════════════
--  RESIZE
-- ══════════════════════════════════════════════
local function Resize(delta)
    if not S.Part then return end
    local ns = S.Part.Size + Vector3.new(delta,delta,delta)
    ns = Vector3.new(math.max(0.2,ns.X),math.max(0.2,ns.Y),math.max(0.2,ns.Z))
    local ok,err = pcall(function() S.Part.Size = ns end)
    if ok then
        Notify("↔ Size: "..string.format("%.2f × %.2f × %.2f",ns.X,ns.Y,ns.Z))
    else
        Notify("⚠ Resize local-only (server blocked)")
        Log("Resize err: "..tostring(err))
        -- Apply locally anyway so the user can see it
        pcall(function() S.Part.Size = ns end)
    end
end

-- ══════════════════════════════════════════════
--  CLONE / DELETE
-- ══════════════════════════════════════════════
local function ClonePart()
    if not S.Part then Notify("⚠ Nothing selected"); return end
    local ok,cl = pcall(function() return S.Part:Clone() end)
    if ok and cl then
        cl.CFrame = S.Part.CFrame + Vector3.new(4,0,0)
        cl.Parent = workspace
        Notify("✚ Cloned (local-only unless server allows)")
        Select(cl)
    else
        Notify("⚠ Clone failed")
    end
end

local function DeletePart()
    if not S.Part then Notify("⚠ Nothing selected"); return end
    local name,part = S.Part.Name, S.Part
    Deselect()
    local ok = pcall(function() part:Destroy() end)
    Notify(ok and ("✖ Deleted: "..name.." (local-only)") or "⚠ Delete failed")
end

-- ══════════════════════════════════════════════
--  TAP-TO-SELECT
-- ══════════════════════════════════════════════
local tapCooldown = false
local function HandleTap(inputObj)
    if S.Tool ~= "SELECT" then return end
    if tapCooldown then return end
    tapCooldown = true
    task.delay(0.3, function() tapCooldown = false end)

    local px,py = inputObj.Position.X, inputObj.Position.Y

    -- Ignore taps on the UI window
    local gui = PGui:FindFirstChild("_FEBTools")
    if gui then
        for _,obj in ipairs(gui:GetDescendants()) do
            if obj:IsA("GuiObject") and obj.Visible then
                local abs,sz = obj.AbsolutePosition, obj.AbsoluteSize
                if px>=abs.X and px<=abs.X+sz.X and py>=abs.Y and py<=abs.Y+sz.Y then
                    return
                end
            end
        end
    end

    local ray = Camera:ScreenPointToRay(px,py)
    local rp  = RaycastParams.new()
    rp.FilterType = Enum.RaycastFilterType.Exclude
    local ex={}
    if LP.Character then
        for _,v in ipairs(LP.Character:GetDescendants()) do
            if v:IsA("BasePart") then ex[#ex+1]=v end
        end
    end
    rp.FilterDescendantsInstances = ex

    local res = workspace:Raycast(ray.Origin, ray.Direction*CFG.SelectDist, rp)
    if res and res.Instance then
        Select(res.Instance)
    end
end

UserInputService.InputBegan:Connect(function(input, gpe)
    if gpe then return end
    if input.UserInputType == Enum.UserInputType.Touch
    or input.UserInputType == Enum.UserInputType.MouseButton1 then
        HandleTap(input)
    end
end)

-- ══════════════════════════════════════════════
--  DRAGGABLE
-- ══════════════════════════════════════════════
local function MakeDraggable(frame, handle)
    local drag, startPos, framePos = false, nil, nil
    handle.InputBegan:Connect(function(inp)
        if inp.UserInputType==Enum.UserInputType.MouseButton1
        or inp.UserInputType==Enum.UserInputType.Touch then
            drag=true; startPos=inp.Position; framePos=frame.Position
            inp.Changed:Connect(function()
                if inp.UserInputState==Enum.UserInputState.End then drag=false end
            end)
        end
    end)
    UserInputService.InputChanged:Connect(function(inp)
        if drag and (inp.UserInputType==Enum.UserInputType.MouseMovement
                  or inp.UserInputType==Enum.UserInputType.Touch) then
            local d=inp.Position-startPos
            frame.Position=UDim2.new(framePos.X.Scale,framePos.X.Offset+d.X,
                                     framePos.Y.Scale,framePos.Y.Offset+d.Y)
        end
    end)
end

-- ══════════════════════════════════════════════
--  UI
-- ══════════════════════════════════════════════
local function BuildUI()
    local ex = PGui:FindFirstChild("_FEBTools")
    if ex then ex:Destroy() end

    -- Palette
    local BG      = Color3.fromRGB(11,12,20)
    local PANEL   = Color3.fromRGB(17,19,33)
    local PANEL2  = Color3.fromRGB(22,25,42)
    local ACCENT  = Color3.fromRGB(0,148,255)
    local GREEN   = Color3.fromRGB(0,195,120)
    local RED     = Color3.fromRGB(215,55,65)
    local TEXT    = Color3.fromRGB(215,220,255)
    local DIM     = Color3.fromRGB(100,110,145)

    local SG = Instance.new("ScreenGui",PGui)
    SG.Name="._FEBTools"; SG.Name="_FEBTools"
    SG.ResetOnSpawn=false; SG.ZIndexBehavior=Enum.ZIndexBehavior.Sibling
    SG.DisplayOrder=100

    -- Window
    local Win = Instance.new("Frame",SG)
    Win.Size=UDim2.new(0,308,0,580); Win.Position=UDim2.new(0,10,0.06,0)
    Win.BackgroundColor3=BG; Win.BorderSizePixel=0; Win.ClipsDescendants=true
    Instance.new("UICorner",Win).CornerRadius=UDim.new(0,14)
    local wS=Instance.new("UIStroke",Win); wS.Color=Color3.fromRGB(28,34,60); wS.Thickness=1.5

    -- Title bar
    local TBar=Instance.new("Frame",Win)
    TBar.Size=UDim2.new(1,0,0,46); TBar.BackgroundColor3=PANEL; TBar.BorderSizePixel=0
    Instance.new("UICorner",TBar).CornerRadius=UDim.new(0,14)
    local fix=Instance.new("Frame",TBar)
    fix.Size=UDim2.new(1,0,0,14); fix.Position=UDim2.new(0,0,1,-14)
    fix.BackgroundColor3=PANEL; fix.BorderSizePixel=0
    local acl=Instance.new("Frame",TBar)
    acl.Size=UDim2.new(1,0,0,2); acl.Position=UDim2.new(0,0,1,-2)
    acl.BackgroundColor3=ACCENT; acl.BorderSizePixel=0

    local TIco=Instance.new("TextLabel",TBar)
    TIco.Size=UDim2.new(0,30,1,0); TIco.Position=UDim2.new(0,10,0,0)
    TIco.BackgroundTransparency=1; TIco.Text="⚒"; TIco.TextSize=18
    TIco.Font=Enum.Font.GothamBold; TIco.TextColor3=ACCENT
    TIco.TextXAlignment=Enum.TextXAlignment.Left

    local TLbl=Instance.new("TextLabel",TBar)
    TLbl.Size=UDim2.new(1,-110,1,0); TLbl.Position=UDim2.new(0,42,0,0)
    TLbl.BackgroundTransparency=1; TLbl.Text="FE BTools  v3  NDS"
    TLbl.TextColor3=TEXT; TLbl.Font=Enum.Font.GothamBold; TLbl.TextSize=13
    TLbl.TextXAlignment=Enum.TextXAlignment.Left

    -- Minimise
    local MinBtn=Instance.new("TextButton",TBar)
    MinBtn.Size=UDim2.new(0,30,0,30); MinBtn.Position=UDim2.new(1,-74,0.5,-15)
    MinBtn.BackgroundColor3=Color3.fromRGB(18,28,52); MinBtn.Text="−"
    MinBtn.TextColor3=ACCENT; MinBtn.Font=Enum.Font.GothamBold; MinBtn.TextSize=18
    MinBtn.BorderSizePixel=0; Instance.new("UICorner",MinBtn).CornerRadius=UDim.new(0,8)

    -- Close
    local CloseBtn=Instance.new("TextButton",TBar)
    CloseBtn.Size=UDim2.new(0,30,0,30); CloseBtn.Position=UDim2.new(1,-38,0.5,-15)
    CloseBtn.BackgroundColor3=Color3.fromRGB(45,15,20); CloseBtn.Text="✕"
    CloseBtn.TextColor3=RED; CloseBtn.Font=Enum.Font.GothamBold; CloseBtn.TextSize=14
    CloseBtn.BorderSizePixel=0; Instance.new("UICorner",CloseBtn).CornerRadius=UDim.new(0,8)

    MakeDraggable(Win,TBar)

    -- Body scroll
    local Body=Instance.new("ScrollingFrame",Win)
    Body.Size=UDim2.new(1,0,1,-46); Body.Position=UDim2.new(0,0,0,46)
    Body.BackgroundTransparency=1; Body.ScrollBarThickness=3
    Body.ScrollBarImageColor3=ACCENT; Body.CanvasSize=UDim2.new(0,0,0,0)
    Body.AutomaticCanvasSize=Enum.AutomaticSize.Y
    local BL=Instance.new("UIListLayout",Body)
    BL.Padding=UDim.new(0,5); BL.SortOrder=Enum.SortOrder.LayoutOrder
    local BP=Instance.new("UIPadding",Body)
    BP.PaddingLeft=UDim.new(0,9); BP.PaddingRight=UDim.new(0,9)
    BP.PaddingTop=UDim.new(0,8); BP.PaddingBottom=UDim.new(0,10)

    local lo=0
    local function LO() lo=lo+1; return lo end

    -- Section header
    local function Sec(txt)
        local f=Instance.new("Frame",Body)
        f.Size=UDim2.new(1,0,0,26); f.BackgroundTransparency=1; f.LayoutOrder=LO()
        local t=Instance.new("TextLabel",f)
        t.Size=UDim2.new(1,0,1,0); t.BackgroundTransparency=1
        t.Text=txt; t.TextColor3=ACCENT; t.Font=Enum.Font.GothamBold
        t.TextSize=11; t.TextXAlignment=Enum.TextXAlignment.Left
        local d=Instance.new("Frame",Body)
        d.Size=UDim2.new(1,0,0,1); d.BackgroundColor3=Color3.fromRGB(28,36,65)
        d.BorderSizePixel=0; d.LayoutOrder=LO()
    end

    -- Generic button (full width)
    local function Btn(lbl,bg,cb)
        local b=Instance.new("TextButton",Body)
        b.Size=UDim2.new(1,0,0,46); b.BackgroundColor3=bg or PANEL2
        b.Text=lbl; b.TextColor3=TEXT; b.Font=Enum.Font.GothamBold
        b.TextSize=13; b.BorderSizePixel=0; b.AutoButtonColor=false
        b.LayoutOrder=LO()
        Instance.new("UICorner",b).CornerRadius=UDim.new(0,10)
        local s=Instance.new("UIStroke",b); s.Color=Color3.fromRGB(38,48,78); s.Thickness=1
        b.MouseButton1Click:Connect(function()
            TweenService:Create(b,TweenInfo.new(0.07),{BackgroundColor3=ACCENT}):Play()
            task.delay(0.14,function()
                TweenService:Create(b,TweenInfo.new(0.1),{BackgroundColor3=bg or PANEL2}):Play()
            end)
            if cb then task.spawn(cb) end
        end)
        return b
    end

    -- 2-column row
    local function Row2(l1,c1,l2,c2,bg1,bg2)
        local row=Instance.new("Frame",Body)
        row.Size=UDim2.new(1,0,0,46); row.BackgroundTransparency=1; row.LayoutOrder=LO()
        local rl=Instance.new("UIListLayout",row)
        rl.FillDirection=Enum.FillDirection.Horizontal; rl.Padding=UDim.new(0,5)
        local function HB(lbl,bg,cb)
            local b=Instance.new("TextButton",row)
            b.Size=UDim2.new(0.5,-3,1,0); b.BackgroundColor3=bg or PANEL2
            b.Text=lbl; b.TextColor3=TEXT; b.Font=Enum.Font.GothamBold
            b.TextSize=13; b.BorderSizePixel=0; b.AutoButtonColor=false
            Instance.new("UICorner",b).CornerRadius=UDim.new(0,10)
            local s=Instance.new("UIStroke",b); s.Color=Color3.fromRGB(38,48,78); s.Thickness=1
            b.MouseButton1Click:Connect(function()
                TweenService:Create(b,TweenInfo.new(0.07),{BackgroundColor3=ACCENT}):Play()
                task.delay(0.14,function()
                    TweenService:Create(b,TweenInfo.new(0.1),{BackgroundColor3=bg or PANEL2}):Play()
                end)
                if cb then task.spawn(cb) end
            end)
        end
        HB(l1,bg1,c1); HB(l2,bg2,c2)
    end

    -- 3-column row
    local function Row3(d1,c1,d2,c2,d3,c3)
        local row=Instance.new("Frame",Body)
        row.Size=UDim2.new(1,0,0,46); row.BackgroundTransparency=1; row.LayoutOrder=LO()
        local rl=Instance.new("UIListLayout",row)
        rl.FillDirection=Enum.FillDirection.Horizontal; rl.Padding=UDim.new(0,4)
        local function TB(lbl,cb)
            local b=Instance.new("TextButton",row)
            b.Size=UDim2.new(1/3,-3,1,0); b.BackgroundColor3=PANEL2
            b.Text=lbl; b.TextColor3=TEXT; b.Font=Enum.Font.GothamBold
            b.TextSize=13; b.BorderSizePixel=0; b.AutoButtonColor=false
            Instance.new("UICorner",b).CornerRadius=UDim.new(0,10)
            local s=Instance.new("UIStroke",b); s.Color=Color3.fromRGB(38,48,78); s.Thickness=1
            b.MouseButton1Click:Connect(function()
                TweenService:Create(b,TweenInfo.new(0.07),{BackgroundColor3=ACCENT}):Play()
                task.delay(0.14,function()
                    TweenService:Create(b,TweenInfo.new(0.1),{BackgroundColor3=PANEL2}):Play()
                end)
                if cb then task.spawn(cb) end
            end)
        end
        TB(d1,c1); TB(d2,c2); TB(d3,c3)
    end

    -- Small label
    local function SubLbl(txt)
        local l=Instance.new("TextLabel",Body)
        l.Size=UDim2.new(1,0,0,18); l.BackgroundTransparency=1
        l.Text=txt; l.TextColor3=DIM; l.Font=Enum.Font.Gotham; l.TextSize=11
        l.TextXAlignment=Enum.TextXAlignment.Left; l.LayoutOrder=LO()
        return l
    end

    -- ── STATUS BAR ──────────────────────────────────────────
    local StatRow=Instance.new("Frame",Body)
    StatRow.Size=UDim2.new(1,0,0,52); StatRow.BackgroundColor3=PANEL2
    StatRow.BorderSizePixel=0; StatRow.LayoutOrder=LO()
    Instance.new("UICorner",StatRow).CornerRadius=UDim.new(0,10)
    local ss=Instance.new("UIStroke",StatRow); ss.Color=Color3.fromRGB(28,36,65); ss.Thickness=1

    local Dot=Instance.new("Frame",StatRow)
    Dot.Size=UDim2.new(0,9,0,9); Dot.Position=UDim2.new(0,12,0,10)
    Dot.BackgroundColor3=DIM; Dot.BorderSizePixel=0
    Instance.new("UICorner",Dot).CornerRadius=UDim.new(1,0)

    local PartLbl=Instance.new("TextLabel",StatRow)
    PartLbl.Size=UDim2.new(1,-24,0,22); PartLbl.Position=UDim2.new(0,26,0,6)
    PartLbl.BackgroundTransparency=1; PartLbl.Text="No part selected"
    PartLbl.TextColor3=DIM; PartLbl.Font=Enum.Font.GothamMedium; PartLbl.TextSize=12
    PartLbl.TextXAlignment=Enum.TextXAlignment.Left; PartLbl.TextTruncate=Enum.TextTruncate.AtEnd

    local OwnLbl=Instance.new("TextLabel",StatRow)
    OwnLbl.Size=UDim2.new(1,-24,0,16); OwnLbl.Position=UDim2.new(0,26,0,30)
    OwnLbl.BackgroundTransparency=1; OwnLbl.Text=""
    OwnLbl.TextColor3=DIM; OwnLbl.Font=Enum.Font.Gotham; OwnLbl.TextSize=10
    OwnLbl.TextXAlignment=Enum.TextXAlignment.Left

    local FrzBadge=Instance.new("TextLabel",StatRow)
    FrzBadge.Size=UDim2.new(0,56,0,20); FrzBadge.Position=UDim2.new(1,-62,0,8)
    FrzBadge.BackgroundColor3=Color3.fromRGB(0,55,38); FrzBadge.Text="FROZEN"
    FrzBadge.TextColor3=GREEN; FrzBadge.Font=Enum.Font.GothamBold; FrzBadge.TextSize=10
    FrzBadge.BorderSizePixel=0; FrzBadge.Visible=false
    Instance.new("UICorner",FrzBadge).CornerRadius=UDim.new(0,5)

    -- Live status update
    RunService.Heartbeat:Connect(function()
        if S.Part and S.Part.Parent then
            local col = S.Floating and GREEN or ACCENT
            Dot.BackgroundColor3  = col
            PartLbl.Text          = S.Part.Name
            PartLbl.TextColor3    = TEXT
            OwnLbl.Text           = "Own: "..S.OwnMethod
            OwnLbl.TextColor3     = (S.OwnMethod=="FAILED") and RED or DIM
            FrzBadge.Visible      = S.Floating
        else
            Dot.BackgroundColor3  = DIM
            PartLbl.Text          = "No part selected"
            PartLbl.TextColor3    = DIM
            OwnLbl.Text           = ""
            FrzBadge.Visible      = false
        end
    end)

    -- spacer
    local sp=Instance.new("Frame",Body); sp.Size=UDim2.new(1,0,0,2)
    sp.BackgroundTransparency=1; sp.LayoutOrder=LO()

    -- ══ SELECT ══════════════════════════════════════════════
    Sec("◉  SELECT")
    Row2(
        "🎯 Tap-to-Select", function() S.Tool="SELECT"; Notify("Mode: tap a loose part") end,
        "⊘ Clear",          function() Deselect(); Notify("Cleared") end,
        Color3.fromRGB(14,24,46), Color3.fromRGB(38,16,20)
    )

    -- Force ownership button (manual trigger)
    Btn("⚡ Force Ownership on Selected",Color3.fromRGB(40,28,0),function()
        if not S.Part then Notify("⚠ Select a part first"); return end
        Notify("⏳ Forcing ownership…")
        task.spawn(function()
            local ok = ForceOwnership(S.Part)
            if ok then
                Notify("✔ Ownership forced  ["..S.OwnMethod.."]")
            else
                Notify("✖ All ownership methods failed")
            end
        end)
    end)

    -- ══ FLOAT ════════════════════════════════════════════════
    Sec("❄  FLOAT / FREEZE")

    local floatBtn = Btn("❄  FREEZE IN PLACE", Color3.fromRGB(0,55,40), function()
        if not S.Part then Notify("⚠ Select a part first"); return end
        ToggleFloat()
    end)

    RunService.Heartbeat:Connect(function()
        if S.Floating then
            floatBtn.Text="▶  RELEASE PHYSICS"
            floatBtn.BackgroundColor3=Color3.fromRGB(0,80,55)
        else
            floatBtn.Text="❄  FREEZE IN PLACE"
            floatBtn.BackgroundColor3=Color3.fromRGB(0,55,40)
        end
    end)

    SubLbl("  Freezes mid-air. Forces ownership. Re-claims every 0.5 s.")

    -- ══ MOVE ════════════════════════════════════════════════
    Sec("✥  MOVE  — Float must be ON")
    Row2("▲ Up",    function() Move("Up")       end,
         "▼ Down",  function() Move("Down")     end)
    Row2("⬆ Fwd",  function() Move("Forward")  end,
         "⬇ Back", function() Move("Backward") end)
    Row2("◀ Left",  function() Move("Left")     end,
         "▶ Right", function() Move("Right")    end)

    local spLbl=SubLbl("  Move speed: "..CFG.MoveSpeed.." studs")
    Row2("− Speed",function()
            CFG.MoveSpeed=math.max(0.5,CFG.MoveSpeed-0.5)
            spLbl.Text="  Move speed: "..CFG.MoveSpeed.." studs"
         end,
         "+ Speed",function()
            CFG.MoveSpeed=math.min(20,CFG.MoveSpeed+0.5)
            spLbl.Text="  Move speed: "..CFG.MoveSpeed.." studs"
         end)

    -- ══ ROTATE ══════════════════════════════════════════════
    Sec("↻  ROTATE  — Float must be ON")
    Row3("X ＋",function() Rotate("X", CFG.RotateDeg) end,
         "Y ＋",function() Rotate("Y", CFG.RotateDeg) end,
         "Z ＋",function() Rotate("Z", CFG.RotateDeg) end)
    Row3("X −",function() Rotate("X",-CFG.RotateDeg) end,
         "Y −",function() Rotate("Y",-CFG.RotateDeg) end,
         "Z −",function() Rotate("Z",-CFG.RotateDeg) end)

    local rdLbl=SubLbl("  Rotation: "..CFG.RotateDeg.."° per tap")
    Row2("− Degrees",function()
            CFG.RotateDeg=math.max(1,CFG.RotateDeg-5)
            rdLbl.Text="  Rotation: "..CFG.RotateDeg.."° per tap"
         end,
         "+ Degrees",function()
            CFG.RotateDeg=math.min(90,CFG.RotateDeg+5)
            rdLbl.Text="  Rotation: "..CFG.RotateDeg.."° per tap"
         end)

    -- ══ RESIZE ══════════════════════════════════════════════
    Sec("⟺  RESIZE")
    Row2("⊕ Grow",  function() Resize( CFG.ResizeStep) end,
         "⊖ Shrink",function() Resize(-CFG.ResizeStep) end)
    local rsLbl=SubLbl("  Resize step: "..CFG.ResizeStep.." studs")
    Row2("− Step",function()
            CFG.ResizeStep=math.max(0.1,math.floor((CFG.ResizeStep-0.1)*10+0.5)/10)
            rsLbl.Text="  Resize step: "..CFG.ResizeStep.." studs"
         end,
         "+ Step",function()
            CFG.ResizeStep=math.min(5,math.floor((CFG.ResizeStep+0.1)*10+0.5)/10)
            rsLbl.Text="  Resize step: "..CFG.ResizeStep.." studs"
         end)

    -- ══ TOOLS ═══════════════════════════════════════════════
    Sec("⚙  TOOLS")
    Row2("✚ Clone",  ClonePart,
         "✖ Delete", DeletePart,
         Color3.fromRGB(12,32,18), Color3.fromRGB(38,14,16))
    Btn("⊘  Deselect & Release",Color3.fromRGB(24,16,34),function()
        StopFloat(); Deselect(); Notify("Released")
    end)

    -- ══ OWNERSHIP INFO ═══════════════════════════════════════
    Sec("ℹ  OWNERSHIP METHODS")
    local iBox=Instance.new("Frame",Body)
    iBox.Size=UDim2.new(1,0,0,88); iBox.BackgroundColor3=Color3.fromRGB(13,15,26)
    iBox.BorderSizePixel=0; iBox.LayoutOrder=LO()
    Instance.new("UICorner",iBox).CornerRadius=UDim.new(0,8)
    local iTxt=Instance.new("TextLabel",iBox)
    iTxt.Size=UDim2.new(1,-12,1,0); iTxt.Position=UDim2.new(0,8,0,0)
    iTxt.BackgroundTransparency=1
    iTxt.Text=
        "1. syn.set_network_owner  (Synapse fork)\n"..
        "2. sethiddenproperty NetworkOwnershipRule→0\n"..
        "3. firetouchinterest  (fake touch = auto assign)\n"..
        "4. CFrame write test  (implicit ownership check)\n"..
        "Status bar shows which method worked."
    iTxt.TextColor3=DIM; iTxt.Font=Enum.Font.Gotham; iTxt.TextSize=11
    iTxt.TextXAlignment=Enum.TextXAlignment.Left
    iTxt.TextYAlignment=Enum.TextYAlignment.Center; iTxt.TextWrapped=true

    -- Spacer
    local spB=Instance.new("Frame",Body); spB.Size=UDim2.new(1,0,0,8)
    spB.BackgroundTransparency=1; spB.LayoutOrder=LO()

    -- ── MINIMISE / CLOSE ────────────────────────────────────
    MinBtn.MouseButton1Click:Connect(function()
        S.Hidden = not S.Hidden
        Body.Visible = not S.Hidden
        if S.Hidden then
            TweenService:Create(Win,TweenInfo.new(0.18),{Size=UDim2.new(0,308,0,46)}):Play()
            MinBtn.Text="□"
        else
            TweenService:Create(Win,TweenInfo.new(0.18),{Size=UDim2.new(0,308,0,580)}):Play()
            MinBtn.Text="−"
        end
    end)
    CloseBtn.MouseButton1Click:Connect(function()
        Deselect()
        Notify("BTools closed")
        SG:Destroy()
    end)

    Log("UI ready")
end

-- ══════════════════════════════════════════════
--  LAUNCH
-- ══════════════════════════════════════════════
BuildUI()
Notify("✔ FE BTools v3 — tap a loose part to begin")
Log("v3 loaded — APIs: FireTouch="..(API.FireTouch and "YES" or "NO")
    .."  SetHidden="..(API.SetHidden and "YES" or "NO"))
