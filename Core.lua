-- Craftsman's Writs Helper
-- Compares Craftsman's Writ rewards with Auction House prices.
-- Supports both the C_AuctionHouse API and the older QueryAuctionItems API.

local ADDON, ns = ...
local addon = {}
_G.CraftsmansWritsHelper = addon

local WRIT_SEARCH = "Craftsman's Writ"
local WRIT_WORD   = "Writ"

local DB                 -- saved variables (set on ADDON_LOADED)
local prices = {}        -- [itemID] = { commodity = bool, listings = { {unit, qty, auctionID, buyout, page} }, time }
local queue, queued = {}, {}
local current            -- task being run
local currentToken = 0
local pendingBuy         -- purchase waiting for confirmation / result
local ahOpen = false
local mode               -- "modern" or "legacy"
local legacy = {}        -- legacy search state
local inLog = {}         -- [writ key] = true while the writ's quest is in the quest log
local writQuestIDs = {}  -- [questID] = true for quests started by writ items in bags

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
local GetItemInfo  = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemCount = (C_Item and C_Item.GetItemCount) or GetItemCount
local GetItemIcon  = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
local C_Container  = C_Container or {}
local GetNumSlots  = C_Container.GetContainerNumSlots or GetContainerNumSlots
local GetSlotItemID = C_Container.GetContainerItemID or GetContainerItemID

-- Messages go to the status line and a log shown by /writs debug.
local logLines = {}
local function Log(msg)
  logLines[#logLines + 1] = date("%H:%M:%S ") .. tostring(msg)
  if #logLines > 300 then table.remove(logLines, 1) end
end
local function Print(msg)
  Log(msg)
  if addon.SetStatus then addon:SetStatus(tostring(msg)) end
end
local function Say(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cffffcc00Writs Helper:|r " .. tostring(msg))
end

local lastErr
local function ErrorHandler(err)
  if err ~= lastErr then
    lastErr = err
    Log("Lua error: " .. tostring(err))
    if debugstack then Log(debugstack(2, 3, 0)) end
    if addon.SetStatus then addon:SetStatus("|cffff4040Something went wrong - type /writs debug|r") end
  end
end
local function Safe(fn, ...) return xpcall(fn, ErrorHandler, ...) end
local function SafeFn(fn) return function(...) Safe(fn, ...) end end

local function Money(copper)
  if not copper then return "|cff888888?|r" end
  copper = math.floor(copper + 0.5)
  local fmt = GetCoinTextureString or (C_CurrencyInfo and C_CurrencyInfo.GetCoinTextureString)
  local function f(c)
    if fmt then return fmt(c) end
    return ("%dg %ds %dc"):format(math.floor(c / 10000), math.floor(c / 100) % 100, c % 100)
  end
  if copper < 0 then return "|cffff4040-|r" .. f(-copper) end
  return f(copper)
end

local function IDFromLink(text)
  if not text then return nil end
  local id = text:match("|Hitem:(%d+)") or text:match("item:(%d+)") or text:match("^%s*(%d+)%s*$")
  return id and tonumber(id)
end

local function RememberID(name, id)
  if name and id and DB then DB.ids[name:lower()] = id end
end

local function ResolveID(name)
  if not name then return nil end
  local id = DB.ids[name:lower()]
  if id then return id end
  local n, link = GetItemInfo(name)
  id = IDFromLink(link)
  if id then RememberID(n or name, id) end
  return id
end

local function ItemName(id, fallback)
  if not id then return fallback or "?" end
  local name = GetItemInfo(id)
  if not name and C_Item and C_Item.RequestLoadItemDataByID then
    C_Item.RequestLoadItemDataByID(id)
  end
  if name then RememberID(name, id) end
  return name or fallback or ("item:" .. id)
end

-- Mailbox contents as last seen, plus purchases made since then.
local function InMail(id)
  if not id or not DB then return 0 end
  return (DB.mail[id] or 0) + (DB.pending[id] or 0)
end

local function Have(id)
  if not id then return 0 end
  return (GetItemCount(id, false) or 0) + InMail(id)
end

local function ReadInbox()
  if not GetInboxNumItems or not DB then return end
  wipe(DB.mail)
  for i = 1, GetInboxNumItems() do
    for j = 1, (ATTACHMENTS_MAX_RECEIVE or 16) do
      local id = IDFromLink(GetInboxItemLink and GetInboxItemLink(i, j))
      if id then
        local _, a, b, c = GetInboxItem(i, j)
        local count = (a == id) and c or b   -- some clients return the itemID second
        if type(count) ~= "number" then count = 1 end
        DB.mail[id] = (DB.mail[id] or 0) + count
      end
    end
  end
  wipe(DB.pending)
end

local function BoughtKey(writKey, itemID) return writKey .. ":" .. itemID end

-- "Craftsman's Writ: Mana Potion" / "Craftsman's Writ - Mana Potion" / "Mana Potion" -> "mana potion"
local function Core(name)
  if not name then return nil end
  local s = name:lower():gsub("craftsman's writ", ""):gsub("^[%s%p]+", ""):gsub("[%s%p]+$", "")
  return s ~= "" and s or name:lower()
end

local function IsWritName(name) return name and name:find(WRIT_WORD, 1, true) ~= nil end

-- Cheapest auction per useful unit when `left` units are still needed.
-- Stacks larger than needed are only used when nothing smaller is listed.
-- Returns index, oversize.
local function PickListing(listings, left, used)
  local function pick(allowBig)
    local best, bestScore
    for i, l in ipairs(listings) do
      if not (used and used[i]) and l.buyout and l.buyout > 0 and (allowBig or l.qty <= left) then
        local score = l.buyout / math.min(l.qty, left)
        if not best or score < bestScore or (score == bestScore and l.qty < listings[best].qty) then
          best, bestScore = i, score
        end
      end
    end
    return best
  end
  local i = pick(false)
  if i then return i, false end
  i = pick(true)
  return i, i ~= nil
end

local function MaxStack(id, name)
  local stack = select(8, GetItemInfo(id))
  if stack then return stack end
  if IsWritName(name or GetItemInfo(id)) then return 1 end
  return nil
end

-- Items per auction. Non-stacking items are always 1; the AH can report the
-- number of identical auctions as the quantity.
local function AuctionQty(id, name, reported)
  local stack = MaxStack(id, name)
  if stack == 1 then return 1 end
  reported = (reported and reported > 0) and reported or 1
  if stack and reported > stack then return stack end
  return reported
end

-- Cost of `n` units. Returns total, complete.
local function CostFor(id, n)
  if n <= 0 then return 0, true end
  local p = id and prices[id]
  if not p then return nil, false end
  local left, total = n, 0
  if p.commodity then
    for _, l in ipairs(p.listings) do
      local take = math.min(left, l.qty)
      total = total + take * l.unit
      left = left - take
      if left <= 0 then return total, true end
    end
  else
    local used = {}
    while left > 0 do
      local i = PickListing(p.listings, left, used)
      if not i then break end
      used[i] = true
      total = total + p.listings[i].buyout
      left = left - p.listings[i].qty
    end
    if left <= 0 then return total, true end
  end
  return (total > 0) and total or nil, false
end

local function SortListings(list)
  table.sort(list, function(a, b) return a.unit < b.unit end)
end

-- ---------------------------------------------------------------------------
-- Writ list
-- ---------------------------------------------------------------------------
local function FindWrit(info, create)
  local core = Core(info.name)
  for _, w in ipairs(DB.writs) do
    if (info.questID and w.questID == info.questID)
      or (info.itemID and w.writItemID == info.itemID)
      or (core and Core(w.name) == core) then
      return w, false
    end
  end
  if not create then return nil end
  local w = {
    key = info.questID and ("q" .. info.questID) or info.itemID and ("i" .. info.itemID)
          or ("n" .. (core or tostring(time()))),
    name = info.name or (info.itemID and ("item:" .. info.itemID)) or "?",
    reagents = {},
  }
  table.insert(DB.writs, w)
  return w, true
end

-- Coin Pouch value: manual setting, else average of opened pouches, else the max.
local POUCHES = ns.Pouches or {}
local POUCH_RANK = {}
for rank, p in pairs(POUCHES) do POUCH_RANK[p.item] = rank end

local function PouchValue(rank)
  local p = POUCHES[rank]
  if not p then return nil end
  if DB.pouchManual[rank] then return DB.pouchManual[rank], "set" end
  local seen = DB.pouchSeen[rank]
  if seen and seen.n > 0 then return seen.total / seen.n, "avg of " .. seen.n end
  return p.maxGold * 10000, "up to"
end

local function RewardOf(w)
  if w.rewardGold then return math.floor(w.rewardGold * 10000 + 0.5), "set" end
  if w.rank and POUCHES[w.rank] then return PouchValue(w.rank) end
  if w.rewardMoney and w.rewardMoney > 0 then return w.rewardMoney, "gold" end
  return nil
end

local function SetReagents(w, learned)
  local old = {}
  for _, r in ipairs(w.reagents) do if r.name then old[r.name:lower()] = r.id end end
  local new = {}
  for _, r in ipairs(learned) do
    local id = r.id or (r.name and (old[r.name:lower()] or ResolveID(r.name)))
    if id and r.name then RememberID(r.name, id) end
    new[#new + 1] = { id = id, name = r.name or ItemName(id), qty = r.qty }
  end
  local changed = #new ~= #w.reagents
  if not changed then
    for i, r in ipairs(new) do
      local o = w.reagents[i]
      if o.qty ~= r.qty or (o.name or "") ~= (r.name or "") or o.id ~= r.id then changed = true break end
    end
  end
  w.reagents = new
  w.learned = true
  return changed
end

local function Describe(w)
  local parts = {}
  for _, r in ipairs(w.reagents) do parts[#parts + 1] = r.qty .. "x " .. (r.name or ItemName(r.id)) end
  return ("%s - needs %s, reward %s"):format(w.name, #parts > 0 and table.concat(parts, ", ") or "?",
    RewardOf(w) and Money(RewardOf(w)) or (w.rewardItem or "?"))
end

-- ---------------------------------------------------------------------------
-- Learning from bags and quests
-- ---------------------------------------------------------------------------
local function ContainerQuestID(bag, slot)
  if C_Container.GetContainerItemQuestInfo then
    local info = C_Container.GetContainerItemQuestInfo(bag, slot)
    return info and info.questID
  elseif GetContainerItemQuestInfo then
    local _, questID = GetContainerItemQuestInfo(bag, slot)
    return questID
  end
end

function addon:LearnFromBags()
  if not GetNumSlots or not GetSlotItemID then return end
  local changed = false
  for bag = 0, (NUM_BAG_SLOTS or 4) do
    for slot = 1, (GetNumSlots(bag) or 0) do
      local id = GetSlotItemID(bag, slot)
      if id then
        local name = GetItemInfo(id)
        if name then
          RememberID(name, id)
          if IsWritName(name) then
            local qid = ContainerQuestID(bag, slot)
            if qid and qid > 0 then writQuestIDs[qid] = true end
            local w, new = FindWrit({ itemID = id, name = name, questID = qid }, true)
            if new then Print("New writ found in bags: " .. name) end
            if not w.writItemID then w.writItemID = id; changed = true end
            if qid and qid > 0 and not w.questID then w.questID = qid; changed = true end
            if w.name:find("^item:") then w.name = name end
            changed = changed or new
          end
        end
      end
    end
  end
  return changed
end

local function IsWritQuest(title, questID)
  if questID and (writQuestIDs[questID] or FindWrit({ questID = questID })) then return true end
  return IsWritName(title)
end

-- "Mana Potion: 3/10", "3/10 Mana Potion", "Mana Potion (3/10)"
local function ParseObjective(text)
  if not text then return end
  local name, _, need = text:match("^%s*(.-)%s*:%s*(%d+)%s*/%s*(%d+)")
  if not name then _, need, name = text:match("^%s*(%d+)%s*/%s*(%d+)%s+(.-)%s*$") end
  if not name then name, _, need = text:match("^%s*(.-)%s*%((%d+)%s*/%s*(%d+)%)") end
  if name and name ~= "" then return name, tonumber(need) end
end

local function LearnQuest(title, questID, objectives, money, rewardItem)
  local w, new = FindWrit({ questID = questID, name = title }, true)
  if questID and not w.questID then w.questID = questID end
  if not w.name or w.name:find("^item:") then w.name = title end
  inLog[w.key] = true
  local changed = new
  if objectives and #objectives > 0 then
    changed = SetReagents(w, objectives) or changed
  end
  if money and money > 0 and w.rewardMoney ~= money then w.rewardMoney = money; changed = true end
  if rewardItem and w.rewardItem ~= rewardItem then w.rewardItem = rewardItem; changed = true end
  if changed then Print((new and "Learned writ: " or "Updated writ: ") .. Describe(w)) end
  return changed
end

function addon:LearnFromQuestLog()
  wipe(inLog)
  if GetQuestLogTitle and GetNumQuestLogEntries then
    local selected = GetQuestLogSelection and GetQuestLogSelection()
    local numEntries = GetNumQuestLogEntries()
    for i = 1, numEntries do
      local title, _, _, isHeader, _, _, _, questID = GetQuestLogTitle(i)
      if title and not isHeader and IsWritQuest(title, questID) then
        local objectives = {}
        if questID and C_QuestLog and C_QuestLog.GetQuestObjectives then
          for _, o in ipairs(C_QuestLog.GetQuestObjectives(questID) or {}) do
            if o.type == "item" then
              local name = ParseObjective(o.text)
              if name then objectives[#objectives + 1] = { name = name, qty = o.numRequired } end
            end
          end
        end
        if #objectives == 0 and GetNumQuestLeaderBoards then
          for j = 1, GetNumQuestLeaderBoards(i) do
            local text, otype = GetQuestLogLeaderBoard(j, i)
            if otype == "item" then
              local name, need = ParseObjective(text)
              if name then objectives[#objectives + 1] = { name = name, qty = need } end
            end
          end
        end
        local money, rewardItem
        local known = FindWrit({ questID = questID, name = title })
        if SelectQuestLogEntry and GetQuestLogRewardMoney
           and not (known and (known.rewardMoney or known.rewardItem)) then
          SelectQuestLogEntry(i)
          money = GetQuestLogRewardMoney()
          if GetNumQuestLogRewards and GetNumQuestLogRewards() > 0 then
            rewardItem = GetQuestLogRewardInfo(1)
          end
        end
        LearnQuest(title, questID, objectives, money, rewardItem)
      end
    end
    if SelectQuestLogEntry and selected then SelectQuestLogEntry(selected) end
  elseif C_QuestLog and C_QuestLog.GetNumQuestLogEntries then
    for i = 1, C_QuestLog.GetNumQuestLogEntries() do
      local info = C_QuestLog.GetInfo(i)
      if info and not info.isHeader and IsWritQuest(info.title, info.questID) then
        local objectives = {}
        for _, o in ipairs(C_QuestLog.GetQuestObjectives(info.questID) or {}) do
          if o.type == "item" then
            local name = ParseObjective(o.text)
            if name then objectives[#objectives + 1] = { name = name, qty = o.numRequired } end
          end
        end
        local money = GetQuestLogRewardMoney and GetQuestLogRewardMoney(info.questID)
        LearnQuest(info.title, info.questID, objectives, money)
      end
    end
  end
end

local function DialogQuestID() return GetQuestID and GetQuestID() or nil end

local function OnQuestDetail()
  local title = GetTitleText and GetTitleText()
  local qid = DialogQuestID()
  if not title or not IsWritQuest(title, qid) then return end
  local rewardItem
  if GetNumQuestRewards and GetNumQuestRewards() > 0 then rewardItem = GetQuestItemInfo("reward", 1) end
  local w, new = FindWrit({ questID = qid, name = title }, true)
  if qid and not w.questID then w.questID = qid end
  local money = GetRewardMoney and GetRewardMoney() or 0
  if money > 0 then w.rewardMoney = money end
  if rewardItem then w.rewardItem = rewardItem end
  if new then Print("Learned writ: " .. title .. " (accept it to learn the required items)") end
end

local function OnQuestProgress()
  local title = GetTitleText and GetTitleText()
  local qid = DialogQuestID()
  if not title or not IsWritQuest(title, qid) then return end
  local learned = {}
  for i = 1, (GetNumQuestItems and GetNumQuestItems() or 0) do
    local name, _, count = GetQuestItemInfo("required", i)
    local id = IDFromLink(GetQuestItemLink("required", i))
    if name or id then learned[#learned + 1] = { id = id, name = name, qty = count or 1 } end
  end
  if #learned > 0 then
    local w = FindWrit({ questID = qid, name = title })
    if w then w.learnedInGame = true end
  end
  LearnQuest(title, qid, learned)
end

local function OnQuestComplete()
  local title = GetTitleText and GetTitleText()
  local qid = DialogQuestID()
  if not title or not IsWritQuest(title, qid) then return end
  local rewardItem
  if GetNumQuestRewards and GetNumQuestRewards() > 0 then rewardItem = GetQuestItemInfo("reward", 1) end
  LearnQuest(title, qid, nil, GetRewardMoney and GetRewardMoney() or 0, rewardItem)
end

-- A pouch leaving the bags and money arriving within 3 seconds = pouch value.
local pouchCounts, lastMoney, recentGain, recentOpen = {}, nil, nil, nil
local function TryPairPouch()
  if not (recentGain and recentOpen) then return end
  if math.abs(recentGain.t - recentOpen.t) <= 3 then
    local rank = POUCH_RANK[recentOpen.id]
    local s = DB.pouchSeen[rank] or { n = 0, total = 0 }
    s.n, s.total = s.n + 1, s.total + recentGain.amount
    s.min = math.min(s.min or recentGain.amount, recentGain.amount)
    s.max = math.max(s.max or recentGain.amount, recentGain.amount)
    DB.pouchSeen[rank] = s
    Log(("%s Coin Pouch gave %s. Average of %d: %s (lowest %s, highest %s)."):format(
      rank, Money(recentGain.amount), s.n, Money(s.total / s.n), Money(s.min), Money(s.max)))
    addon:Refresh()
  end
  recentGain, recentOpen = nil, nil
end

local function CheckPouches()
  for id in pairs(POUCH_RANK) do
    local c = GetItemCount(id, false) or 0
    if pouchCounts[id] and c < pouchCounts[id] then
      recentOpen = { id = id, t = GetTime() }
      TryPairPouch()
    end
    pouchCounts[id] = c
  end
end

local function CheckMoney()
  local m = GetMoney()
  if lastMoney and m > lastMoney then
    recentGain = { amount = m - lastMoney, t = GetTime() }
    TryPairPouch()
  end
  lastMoney = m
end

function addon:LearnAll()
  self:LearnFromBags()
  self:LearnFromQuestLog()
  self:Refresh()
end

-- ---------------------------------------------------------------------------
-- Filters
-- ---------------------------------------------------------------------------
local SHOWS = { "Not done", "All", "Profitable", "Owned", "Done" }
local SORTS = { "Profit", "Zone", "Name" }
local writsOnAH       -- [writItemID] = true if seen in the last scan; nil before any scan

local function Owned(w)
  return inLog[w.key] or (w.writItemID and Have(w.writItemID) > 0)
end

local completedCache
local function QuestDone(questID)
  if not questID then return false end
  if C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted then
    return C_QuestLog.IsQuestFlaggedCompleted(questID) and true or false
  elseif IsQuestFlaggedCompleted then
    return IsQuestFlaggedCompleted(questID) and true or false
  elseif GetQuestsCompleted then
    completedCache = completedCache or GetQuestsCompleted()
    return completedCache[questID] and true or false
  end
  return false
end
function addon:ClearCompletedCache() completedCache = nil end

local function IsDone(w) return not inLog[w.key] and QuestDone(w.questID) end

-- ---------------------------------------------------------------------------
-- Scan queue (one AH search at a time)
-- tasks: { kind = "item", id, writs } | { kind = "browse", text, exact, pages, done(list), partial(list) }
--        | { kind = "items" }
-- ---------------------------------------------------------------------------
local ProcessQueue, Backend = nil, {}

local function TaskKey(t) return t.kind .. ":" .. tostring(t.id or t.text or "") end

local function Enqueue(t, front)
  local k = TaskKey(t)
  if queued[k] then return end
  queued[k] = t
  if front then table.insert(queue, 1, t) else table.insert(queue, t) end
end

local function EnqueueItem(id) if id then Enqueue({ kind = "item", id = id }) end end

local refreshPending = false
function addon:RefreshSoon()
  if refreshPending then return end
  refreshPending = true
  C_Timer.After(0.3, function() refreshPending = false; addon:Refresh() end)
end

-- "scanning", "queued" or nil
function addon.ScanState(id)
  if not id then return nil end
  if current and current.kind == "item" and current.id == id then return "scanning" end
  if queued["item:" .. id] then return "queued" end
  return nil
end

-- done, total (total is nil until the item phase starts)
function addon.ScanProgress()
  if not addon.scanning then return nil end
  if not addon.itemsPhase then return 0, nil end
  local left = #queue + (current and 1 or 0)
  return addon.scanDone or 0, (addon.scanDone or 0) + left
end

local function FinishCurrent()
  local t = current
  current = nil
  legacy.purpose = nil
  if t and t.kind == "item" and prices[t.id] then
    local p = prices[t.id]
    Log(("  %s: %d listing(s), cheapest %s"):format(ItemName(t.id), #p.listings,
      p.listings[1] and Money(p.listings[1].unit) or "none"))
  end
  if t and t.kind == "item" and addon.itemsPhase then addon.scanDone = (addon.scanDone or 0) + 1 end
  addon:RefreshSoon()
  if t and t.after then Safe(t.after) end
  if addon.deferredBuy and not current then
    local r = addon.deferredBuy
    addon.deferredBuy = nil
    addon:FreshBuy(r.writKey, r.id, r.need, r.retries, r.expected)
    return
  end
  C_Timer.After(0.01, SafeFn(ProcessQueue))
end

local function FinishBrowse(list)
  local t = current
  if t and t.done then Safe(t.done, list) end
  FinishCurrent()
end

local function BrowsePage()
  if current and current.kind == "browse" and current.partial then
    Safe(current.partial, Backend[mode].BrowseList())
    addon:RefreshSoon()
  end
end

local function CouldProfit(key)
  local w
  for _, x in ipairs(DB.writs) do if x.key == key then w = x break end end
  if not w or IsDone(w) then return false end
  local reward = RewardOf(w)
  if not reward then return true end
  local known = 0
  if w.writItemID and not Owned(w) then known = known + (CostFor(w.writItemID, 1) or 0) end
  for _, r in ipairs(w.reagents) do
    if r.id then known = known + (CostFor(r.id, math.max(r.qty - Have(r.id), 0)) or 0) end
  end
  return known < reward
end

function ProcessQueue()
  if current or not ahOpen or pendingBuy or addon.paused then return end
  local t = table.remove(queue, 1)
  if not t then
    if addon.scanning then
      addon.scanning, addon.itemsPhase = false, false
      addon:SetStatus("Scan finished.")
      Log("Scan finished.")
      addon:Refresh()
    end
    return
  end
  queued[TaskKey(t)] = nil

  if t.kind == "items" then
    -- Queue items per writ, best margin first. Skips done writs, writs not on
    -- the AH, writs costing more than the reward, owned items and fresh prices.
    local cands, skipped = {}, 0
    for _, w in ipairs(DB.writs) do
      local owned = Owned(w)
      local available = owned or not writsOnAH or (w.writItemID and writsOnAH[w.writItemID])
      if available and not IsDone(w) then
        local writCost = owned and 0 or (w.writItemID and CostFor(w.writItemID, 1))
        local reward = RewardOf(w)
        if writCost and reward and writCost >= reward then
          skipped = skipped + 1
        else
          cands[#cands + 1] = { w = w, margin = (reward or 0) - (writCost or 0) }
        end
      end
    end
    table.sort(cands, function(a, b) return a.margin > b.margin end)
    for _, c in ipairs(cands) do
      local w = c.w
      local function want(id)
        local k = "item:" .. id
        if queued[k] then
          if queued[k].writs then table.insert(queued[k].writs, w.key) end
          return
        end
        Enqueue({ kind = "item", id = id, writs = { w.key } })
      end
      if w.writItemID and not Owned(w) and not prices[w.writItemID] then want(w.writItemID) end
      for _, r in ipairs(w.reagents) do
        r.id = r.id or ResolveID(r.name)
        local p = r.id and prices[r.id]
        if r.id and Have(r.id) < r.qty and not (p and p.time and time() - p.time < 180) then want(r.id) end
      end
    end
    addon.itemsPhase, addon.scanDone = true, 0
    Log(("Pricing %d writ(s) with %d searches; %d skipped (writ costs more than the reward)."):format(#cands, #queue, skipped))
    addon:RefreshSoon()
    return ProcessQueue()
  end

  if t.kind == "item" and t.writs then
    local any = false
    for _, key in ipairs(t.writs) do if CouldProfit(key) then any = true break end end
    if not any then
      Log("  " .. ItemName(t.id) .. ": skipped, its writs can't make a profit.")
      addon.scanDone = (addon.scanDone or 0) + 1
      return ProcessQueue()
    end
  end

  if not Backend[mode].Ready() then
    Enqueue(t, true)
    C_Timer.After(0.2, SafeFn(ProcessQueue))
    return
  end
  current = t
  currentToken = currentToken + 1
  local token = currentToken
  if t.kind == "item" then
    local done, total = addon.ScanProgress()
    addon:SetStatus(total and ("Pricing %s  %s%d / %d|r"):format(ItemName(t.id), "|cff808080", done + 1, total)
      or ("Checking %s..."):format(ItemName(t.id)))
    Backend[mode].Search(t.id)
  else
    addon:SetStatus(("Searching \"%s\"..."):format(t.text))
    Backend[mode].Browse(t.text, t.exact, t.pages or 1)
  end
  addon:RefreshSoon()
  -- give up after 20 seconds without progress
  t.lastProgress = GetTime()
  local function watchdog()
    if current ~= t or token ~= currentToken then return end
    if GetTime() - (t.lastProgress or 0) < 20 then
      C_Timer.After(2, SafeFn(watchdog))
      return
    end
    if t.kind == "item" then
      Print("  " .. ItemName(t.id) .. ": no answer, skipped.")
      prices[t.id] = prices[t.id] or { commodity = false, listings = {}, time = time() }
      FinishCurrent()
    else
      Print("  Search \"" .. t.text .. "\" stopped answering; using the results so far.")
      FinishBrowse(Backend[mode].BrowseList())
    end
  end
  C_Timer.After(2, SafeFn(watchdog))
end

local function Progress()
  if current then current.lastProgress = GetTime() end
end

function addon:StopScan()
  for k = #queue, 1, -1 do
    if not queue[k].after then queued[TaskKey(queue[k])] = nil; table.remove(queue, k) end
  end
  addon.scanning, addon.itemsPhase = false, false
  addon:SetStatus("Scan stopped.")
  addon:Refresh()
end

local function ApplyWritList(list)
  local n = 0
  writsOnAH = writsOnAH or {}
  DB.writsOnAH = writsOnAH
  for _, r in ipairs(list) do
    local name = r.name or GetItemInfo(r.id)
    if not name or IsWritName(name) then
      n = n + 1
      local w, new = FindWrit({ itemID = r.id, name = name }, true)
      w.writItemID = w.writItemID or r.id
      if new and not writsOnAH[r.id] then Log("New writ on the AH: " .. (name or ("item:" .. r.id))) end
      writsOnAH[r.id] = true
      if r.unit and r.unit > 0 then
        prices[r.id] = { commodity = false, time = time(), fromBrowse = true,
                         listings = { { unit = r.unit, qty = 1, buyout = r.unit } } }
      end
      if name and w.name:find("^item:") then w.name = name end
    end
  end
  return n
end

function addon:ScanAll()
  if not ahOpen then Print("Open the Auction House first.") return end
  if not mode then Print("No usable Auction House API found. Type /writs debug.") return end
  if addon.scanning then addon:StopScan() return end
  addon:LearnFromBags()

  -- writs on sale
  Enqueue({ kind = "browse", text = WRIT_SEARCH, exact = false, pages = 60,
    partial = ApplyWritList,
    done = function(list)
      writsOnAH = {}
      local n = ApplyWritList(list)
      Log(("Found %d writ(s) on the Auction House."):format(n))
      for _, w in ipairs(DB.writs) do
        if w.writItemID and not writsOnAH[w.writItemID] then
          prices[w.writItemID] = { commodity = false, listings = {}, time = time() }
        end
      end
    end })

  -- item IDs for reagents only known by name
  local wanted = {}
  for _, w in ipairs(DB.writs) do
    for _, r in ipairs(w.reagents) do
      r.id = r.id or ResolveID(r.name)
      if not r.id and r.name and not wanted[r.name:lower()] then
        wanted[r.name:lower()] = true
        local name = r.name
        Enqueue({ kind = "browse", text = name, exact = true, pages = 1, done = function(list)
          for _, x in ipairs(list) do
            local xn = x.name or GetItemInfo(x.id)
            if xn and xn:lower() == name:lower() then RememberID(xn, x.id) break end
          end
          if not ResolveID(name) then Log("  " .. name .. ": not on the Auction House.") end
        end })
      end
    end
  end

  Enqueue({ kind = "items" })
  addon.scanning, addon.itemsPhase, addon.scanDone = true, false, 0
  Log(("Scanning using the %s Auction House API..."):format(mode))
  addon:Refresh()
  ProcessQueue()
end

-- ---------------------------------------------------------------------------
-- Modern backend (C_AuctionHouse)
-- ---------------------------------------------------------------------------
Backend.modern = {}
local modernBrowse = {}

local function PriceSorts()
  if Enum and Enum.AuctionHouseSortOrder then
    return { { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false } }
  end
  return {}
end

function Backend.modern.Ready()
  return C_AuctionHouse.IsThrottledMessageSystemReady == nil
      or C_AuctionHouse.IsThrottledMessageSystemReady()
end

function Backend.modern.Search(id)
  C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(id), PriceSorts(), true)
end

function Backend.modern.Browse(text, exact, pages)
  modernBrowse.requests, modernBrowse.pages = 0, pages
  C_AuctionHouse.SendBrowseQuery({ searchString = text, sorts = PriceSorts(), filters = {}, itemClassFilters = {} })
end

function Backend.modern.OnBrowse()
  if not (current and current.kind == "browse") then return end
  Progress()
  if not C_AuctionHouse.HasFullBrowseResults() and modernBrowse.requests < (modernBrowse.pages or 1) then
    modernBrowse.requests = modernBrowse.requests + 1
    local t = current
    local function more()
      if current ~= t then return end
      if Backend.modern.Ready() then C_AuctionHouse.RequestMoreBrowseResults()
      else C_Timer.After(0.3, SafeFn(more)) end
    end
    more()
    addon:SetStatus(("Searching \"%s\"... %d results so far"):format(t.text, #(C_AuctionHouse.GetBrowseResults() or {})))
    BrowsePage()
    return
  end
  FinishBrowse(Backend.modern.BrowseList())
end

function Backend.modern.BrowseList()
  local list = {}
  for _, r in ipairs(C_AuctionHouse.GetBrowseResults() or {}) do
    local id = r.itemKey and r.itemKey.itemID
    if id then
      local name = GetItemInfo(id)
      if not name and C_AuctionHouse.GetItemKeyInfo then
        local ki = C_AuctionHouse.GetItemKeyInfo(r.itemKey)
        name = ki and ki.itemName
      end
      if name then RememberID(name, id) end
      list[#list + 1] = { id = id, name = name, unit = r.minPrice }
    end
  end
  return list
end

function Backend.modern.ReadCommodity(id)
  local list = {}
  for i = 1, C_AuctionHouse.GetNumCommoditySearchResults(id) do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
    if r then
      local qty = r.quantity - (r.numOwnerItems or 0)
      if qty > 0 then list[#list + 1] = { unit = r.unitPrice, qty = qty } end
    end
  end
  SortListings(list)
  prices[id] = { commodity = true, listings = list, time = time() }
end

function Backend.modern.ReadItem(itemKey)
  local id, list = itemKey.itemID, {}
  for i = 1, C_AuctionHouse.GetNumItemSearchResults(itemKey) do
    local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
    if r and r.buyoutAmount and r.buyoutAmount > 0 and not r.containsOwnerItem then
      local qty = AuctionQty(id, nil, r.quantity)
      list[#list + 1] = { unit = r.buyoutAmount / qty, qty = qty,
                          auctionID = r.auctionID, buyout = r.buyoutAmount }
    end
  end
  SortListings(list)
  prices[id] = { commodity = false, listings = list, time = time() }
end

-- ---------------------------------------------------------------------------
-- Legacy backend (QueryAuctionItems / GetAuctionItemInfo / PlaceAuctionBid)
-- ---------------------------------------------------------------------------
Backend.legacy = {}
local MAX_ITEM_PAGES = 5

function Backend.legacy.Ready()
  return CanSendAuctionQuery() and true or false
end

local function LegacySend(text, page, exact)
  legacy.text, legacy.page, legacy.exact, legacy.waiting = text, page, exact, true
  QueryAuctionItems(text, nil, nil, page, false, nil, false, exact)
end

local function LegacyRows(page)
  local rows, me = {}, UnitName("player")
  for i = 1, (GetNumAuctionItems("list") or 0) do
    local name, _, count, _, _, _, _, _, _, buyout, _, _, _, owner, _, _, itemId = GetAuctionItemInfo("list", i)
    if itemId then
      count = AuctionQty(itemId, name, count)
      rows[#rows + 1] = { id = itemId, name = name, qty = count, buyout = buyout or 0,
                          unit = (buyout or 0) / count, page = page, index = i, own = owner == me }
      if name then RememberID(name, itemId) end
    end
  end
  return rows
end

local function LegacyNextPage(maxPages)
  local _, total = GetNumAuctionItems("list")
  total = total or 0
  if (legacy.page + 1) * 50 < total and legacy.page + 1 < maxPages then
    local t, page = current, legacy.page + 1
    local function send()
      if current ~= t then return end
      if CanSendAuctionQuery() then LegacySend(legacy.text, page, legacy.exact)
      else C_Timer.After(0.3, SafeFn(send)) end
    end
    C_Timer.After(0.3, SafeFn(send))
    return true
  end
end

function Backend.legacy.Search(id)
  local name = GetItemInfo(id)
  if not name then
    legacy.retries = legacy.retries or {}
    legacy.retries[id] = (legacy.retries[id] or 0) + 1
    local t = current
    current = nil
    if legacy.retries[id] < 4 then Enqueue(t) else Print("Unknown item " .. id .. ", skipped.") end
    C_Timer.After(0.5, SafeFn(ProcessQueue))
    return
  end
  legacy.purpose, legacy.list = "item", {}
  LegacySend(name, 0, true)
end

function Backend.legacy.Browse(text, exact, pages)
  legacy.purpose, legacy.agg, legacy.pages = "browse", {}, pages
  legacy.aggList = function()
    local list = {}
    for _, v in pairs(legacy.agg) do list[#list + 1] = v end
    return list
  end
  LegacySend(text, 0, exact)
end

function Backend.legacy.BrowseList()
  return legacy.aggList and legacy.aggList() or {}
end

function Backend.legacy.OnListUpdate()
  if not legacy.waiting then return end
  legacy.waiting = false

  if legacy.purpose == "buy" then
    Backend.legacy.OnBuyPage()
  elseif legacy.purpose == "browse" and current and current.kind == "browse" then
    Progress()
    local _, total = GetNumAuctionItems("list")
    addon:SetStatus(("Searching \"%s\"... page %d of %d"):format(current.text, legacy.page + 1,
      math.max(1, math.ceil((total or 0) / 50))))
    for _, r in ipairs(LegacyRows(legacy.page)) do
      local a = legacy.agg[r.id]
      if not a then a = { id = r.id, name = r.name }; legacy.agg[r.id] = a end
      if r.buyout > 0 and (not a.unit or r.unit < a.unit) then a.unit = r.unit end
    end
    if not LegacyNextPage(legacy.pages or 1) then FinishBrowse(legacy.aggList()) else BrowsePage() end
  elseif legacy.purpose == "item" and current and current.kind == "item" then
    Progress()
    local id = current.id
    for _, r in ipairs(LegacyRows(legacy.page)) do
      if r.id == id and r.buyout > 0 and not r.own then legacy.list[#legacy.list + 1] = r end
    end
    if not LegacyNextPage(MAX_ITEM_PAGES) then
      SortListings(legacy.list)
      prices[id] = { commodity = false, listings = legacy.list, time = time() }
      FinishCurrent()
    end
  end
end

-- Legacy: re-query the listing's page and find the same auction before buying.
function Backend.legacy.Buy(req)
  local id, need = req.id, req.need
  local li = PickListing(prices[id].listings, need)
  if not li then Print("No buyout auction for " .. ItemName(id) .. ".") addon:EndBuy() return end
  local l = prices[id].listings[li]
  local name = GetItemInfo(id)
  if not name then Print("Item info not loaded yet, try again.") addon:EndBuy() return end
  local pb = { writKey = req.writKey, id = id, listing = l, legacy = true, need = need,
               retries = req.retries, expected = req.expected, started = GetTime() }
  pendingBuy = pb
  legacy.purpose = "buy"
  addon:SetStatus("Looking up the cheapest " .. name .. "...")
  local function send()
    if pendingBuy ~= pb then return end
    if CanSendAuctionQuery() then LegacySend(name, l.page or 0, true)
    else C_Timer.After(0.3, SafeFn(send)) end
  end
  send()
  C_Timer.After(15, SafeFn(function()
    if pendingBuy == pb and not pb.offered then addon:BuyFailed(pb, "no answer from the Auction House") end
  end))
end

function Backend.legacy.OnBuyPage()
  local pb = pendingBuy
  legacy.purpose = nil
  if not pb then return end
  local want = pb.listing
  local found
  for _, r in ipairs(LegacyRows(want.page or 0)) do
    if r.id == pb.id and not r.own and r.qty == want.qty and r.buyout == want.buyout then found = r break end
  end
  if not found then
    addon:BuyFailed(pb, "that auction was sold or changed")
    return
  end
  pb.offered = true
  addon.paused = true
  local text = ("Buy %dx %s for %s?\n(you need %d)"):format(found.qty, ItemName(pb.id), Money(found.buyout), pb.need or 1)
  if pb.need and found.qty > pb.need then
    text = text .. ("\n|cffff4040Only stacks bigger than you need are for sale: you would get %d extra.|r"):format(found.qty - pb.need)
  end
  StaticPopup_Show("CWH_CONFIRM", text, nil, {
    accept = function()
      if pendingBuy ~= pb then return end
      local _, _, _, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemId = GetAuctionItemInfo("list", found.index)
      if itemId ~= pb.id or buyout ~= found.buyout then
        addon:BuyFailed(pb, "the auction list changed")
        return
      end
      pb.cost, pb.n = found.buyout, found.qty
      pb.awaitConfirm = true
      PlaceAuctionBid("list", found.index, found.buyout)
      addon:WatchPurchase(pb)
    end,
    cancel = function() if pendingBuy == pb then addon:EndBuy() end end,
  })
end

-- ---------------------------------------------------------------------------
-- Buying (shared)
-- ---------------------------------------------------------------------------
local function MarkBought(writKey, id, cost, qty)
  local k = BoughtKey(writKey, id)
  local e = DB.bought[k] or { n = 0 }
  e.n, e.t, e.cost = e.n + 1, time(), cost
  e.qty = (e.qty or 0) + (qty or 0)
  DB.bought[k] = e
  if qty and qty > 0 then DB.pending[id] = (DB.pending[id] or 0) + qty end
  Print(("Bought %dx %s (%s). It's in your mailbox."):format(qty or 0, ItemName(id), Money(cost)))
end

StaticPopupDialogs["CWH_CONFIRM"] = {
  text = "%s",
  button1 = YES, button2 = NO,
  OnAccept = function(self, data) Safe(data.accept) end,
  OnCancel = function(self, data) if data.cancel then Safe(data.cancel) end end,
  timeout = 0, whileDead = 1, hideOnEscape = 1,
}

-- Buy flow: search the item again, confirm at the current price, buy.
-- On failure the item is searched again and offered up to 2 more times.
function addon:EndBuy()
  pendingBuy = nil
  addon.paused = false
  addon:Refresh()
  C_Timer.After(0.3, SafeFn(ProcessQueue))
end

function addon:BuySucceeded(pb)
  if pendingBuy ~= pb then return end
  MarkBought(pb.writKey, pb.id, pb.cost, pb.n)
  local p = prices[pb.id]
  for k, x in ipairs(p and p.listings or {}) do if x == pb.listing then table.remove(p.listings, k) break end end
  addon:EndBuy()
  EnqueueItem(pb.id)
end

function addon:BuyFailed(pb, reason)
  if pendingBuy == pb then pendingBuy = nil end
  StaticPopup_Hide("CWH_CONFIRM")
  local retries = (pb.retries or 0) + 1
  if retries > 2 then
    Print(("Could not buy %s (%s). Press Buy again to retry."):format(ItemName(pb.id), reason or "failed"))
    addon:EndBuy()
    return
  end
  Print(("Could not buy %s (%s). Fetching the current price..."):format(ItemName(pb.id), reason or "failed"))
  addon.paused = false
  addon:FreshBuy(pb.writKey, pb.id, pb.need or pb.n or 1, retries, pb.expected)
end

-- Fallback when no purchase event arrives within 8 seconds.
function addon:WatchPurchase(pb)
  C_Timer.After(8, SafeFn(function()
    if pendingBuy ~= pb then return end
    if pb.auctionID then
      -- if the auction is gone, the purchase went through
      pendingBuy, addon.paused = nil, false
      for k = #queue, 1, -1 do
        if queue[k].kind == "item" and queue[k].id == pb.id then table.remove(queue, k) end
      end
      queued["item:" .. pb.id] = nil
      Enqueue({ kind = "item", id = pb.id, after = function()
        local still = false
        for _, x in ipairs(prices[pb.id] and prices[pb.id].listings or {}) do
          if x.auctionID == pb.auctionID then still = true break end
        end
        if still then
          Print(("Buying %s didn't go through. Cheapest now: %s. Press Buy to try again."):format(
            ItemName(pb.id), Money(prices[pb.id].listings[1] and prices[pb.id].listings[1].buyout)))
        else
          MarkBought(pb.writKey, pb.id, pb.cost, pb.n)
        end
        addon:EndBuy()
      end }, true)
      ProcessQueue()
    else
      Print("No answer from the server about buying " .. ItemName(pb.id) ..
        ". Check your mailbox before buying it again.")
      addon:EndBuy()
      EnqueueItem(pb.id); ProcessQueue()
    end
  end))
end

function addon:FreshBuy(writKey, id, need, retries, expected)
  local req = { writKey = writKey, id = id, need = need, retries = retries or 0, expected = expected }
  if current then
    addon.deferredBuy = req
    addon:SetStatus(("Buying %s right after the current search..."):format(ItemName(id)))
    return
  end
  for k = #queue, 1, -1 do
    if queue[k].kind == "item" and queue[k].id == id then table.remove(queue, k) end
  end
  queued["item:" .. id] = nil
  Enqueue({ kind = "item", id = id, after = function() addon:OfferBuy(req) end }, true)
  addon:SetStatus("Checking the current price of " .. ItemName(id) .. "...")
  ProcessQueue()
end

function addon:OfferBuy(req)
  local id, n = req.id, req.need
  local p = prices[id]
  if not p or #p.listings == 0 then
    Print(ItemName(id) .. " is no longer on the Auction House.")
    addon:EndBuy()
    return
  end
  if p.commodity then
    -- commodity purchases have to start from a click
    Print(("Current price for %dx %s: %s. Press Buy again to buy."):format(n, ItemName(id), Money(CostFor(id, n))))
    addon:EndBuy()
    return
  end
  if mode == "legacy" then
    Backend.legacy.Buy(req)
    return
  end
  local li, oversize = PickListing(p.listings, n)
  if not li then Print("No buyout auction for " .. ItemName(id) .. ".") addon:EndBuy() return end
  local l = p.listings[li]
  addon.paused = true
  local text = ("Buy %dx %s for %s?\n(you need %d)"):format(l.qty, ItemName(id), Money(l.buyout), n)
  if req.expected and math.abs(req.expected - l.buyout) >= 1 then
    text = text .. ("\n|cffffff00Price changed: the scan said %s.|r"):format(Money(req.expected))
  end
  if oversize then
    text = text .. ("\n|cffff4040Only stacks bigger than you need are for sale: you would get %d extra.|r"):format(l.qty - n)
  end
  StaticPopup_Show("CWH_CONFIRM", text, nil, {
    accept = function()
      local pb = { writKey = req.writKey, id = id, n = l.qty, cost = l.buyout, auctionID = l.auctionID,
                   listing = l, need = n, retries = req.retries, expected = l.buyout,
                   awaitConfirm = true, started = GetTime() }
      pendingBuy = pb
      C_AuctionHouse.PlaceBid(l.auctionID, l.buyout)
      addon:WatchPurchase(pb)
    end,
    cancel = function() addon:EndBuy() end,
  })
end

function addon:Buy(writKey, id, n)
  if not ahOpen then Print("Open the Auction House first.") return end
  if pendingBuy then
    if GetTime() - (pendingBuy.started or 0) > 30 then pendingBuy = nil  -- stale: clear it
    else Print("A purchase is already in progress.") return end
  end
  if not n or n <= 0 then Print("You already have enough " .. ItemName(id) .. ".") return end
  local p = prices[id]
  local expected = p and CostFor(id, n)

  if mode == "modern" and p and p.commodity then
    local pb = { writKey = writKey, id = id, n = n, need = n, commodity = true, expected = expected, started = GetTime() }
    pendingBuy = pb
    C_AuctionHouse.StartCommoditiesPurchase(id, n)
    C_Timer.After(10, SafeFn(function()
      if pendingBuy == pb and not pb.priced then addon:BuyFailed(pb, "no price from the server") end
    end))
    return
  end
  addon:FreshBuy(writKey, id, n, 0, expected)
end

-- ---------------------------------------------------------------------------
-- UI
-- ---------------------------------------------------------------------------
local ROW_H, WIDTH, HEIGHT = 24, 880, 660
local PAD = 16
local NAME_X, NAME_W = 22, 380
local QTY_X, QTY_W = 410, 120
local COST_X, COST_W = 535, 150
local BUY_X = 700

local C = {
  bg      = { 0.075, 0.078, 0.09, 0.97 },
  bar     = { 0.10, 0.105, 0.12, 1 },
  border  = { 0.22, 0.23, 0.26, 1 },
  row     = { 1, 1, 1, 0.035 },
  hover   = { 1, 1, 1, 0.06 },
  btn     = { 0.15, 0.155, 0.175, 1 },
  btnHi   = { 0.21, 0.215, 0.24, 1 },
  good    = { 0.30, 0.85, 0.45 },
  bad     = { 0.90, 0.32, 0.30 },
  muted   = { 0.50, 0.52, 0.56 },
  accent  = { 0.95, 0.78, 0.35 },
}
local function Hex(c) return ("|cff%02x%02x%02x"):format(c[1] * 255, c[2] * 255, c[3] * 255) end
local GOOD, BAD, MUTED, ACCENT = Hex(C.good), Hex(C.bad), Hex(C.muted), Hex(C.accent)

local function Solid(tex, c, a)
  if tex.SetColorTexture then tex:SetColorTexture(c[1], c[2], c[3], a or c[4] or 1)
  else tex:SetTexture(c[1], c[2], c[3], a or c[4] or 1) end
end

local function Flat(frame, bg, border)
  if not frame.SetBackdrop then Mixin(frame, BackdropTemplateMixin) end
  frame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
  frame:SetBackdropColor(bg[1], bg[2], bg[3], bg[4] or 1)
  frame:SetBackdropBorderColor(border[1], border[2], border[3], border[4] or 1)
end

local function FlatButton(parent, w, h, text)
  local b = CreateFrame("Button", nil, parent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  b:SetSize(w, h)
  Flat(b, C.btn, C.border)
  local fs = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  fs:SetPoint("CENTER")
  b:SetFontString(fs)
  b:SetText(text or "")
  b:SetScript("OnEnter", function(self) if self:IsEnabled() then self:SetBackdropColor(unpack(C.btnHi)) end end)
  b:SetScript("OnLeave", function(self) self:SetBackdropColor(unpack(C.btn)) end)
  b:SetScript("OnDisable", function(self) self:SetAlpha(0.35) end)
  b:SetScript("OnEnable", function(self) self:SetAlpha(1) end)
  return b
end

local function MakeWindow(name, w, h, titleText)
  local fr = CreateFrame("Frame", name, UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  fr:SetSize(w, h)
  Flat(fr, C.bg, C.border)
  fr:SetFrameStrata("HIGH")
  fr:SetMovable(true); fr:EnableMouse(true); fr:SetClampedToScreen(true)
  fr:RegisterForDrag("LeftButton")
  fr:SetScript("OnDragStart", fr.StartMoving)
  fr:SetScript("OnDragStop", fr.StopMovingOrSizing)
  fr:Hide()
  local bar = fr:CreateTexture(nil, "BACKGROUND", nil, 1)
  bar:SetPoint("TOPLEFT", 1, -1); bar:SetPoint("TOPRIGHT", -1, -1); bar:SetHeight(30)
  Solid(bar, C.bar)
  local line = fr:CreateTexture(nil, "BORDER")
  line:SetPoint("TOPLEFT", bar, "BOTTOMLEFT"); line:SetPoint("TOPRIGHT", bar, "BOTTOMRIGHT"); line:SetHeight(1)
  Solid(line, C.border)
  local t = fr:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  t:SetPoint("LEFT", bar, "LEFT", PAD, 0)
  t:SetText(titleText or "")
  t:SetTextColor(unpack(C.accent))
  fr.titleText = t
  local close = CreateFrame("Button", nil, fr)
  close:SetSize(30, 30); close:SetPoint("TOPRIGHT", 0, 0)
  local x = close:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
  x:SetPoint("CENTER", 0, 1); x:SetText("x"); x:SetTextColor(unpack(C.muted))
  close:SetScript("OnEnter", function() x:SetTextColor(1, 1, 1) end)
  close:SetScript("OnLeave", function() x:SetTextColor(unpack(C.muted)) end)
  close:SetScript("OnClick", function() fr:Hide() end)
  return fr
end

local function MakeScroll(parent, top, bottom, step)
  local sf = CreateFrame("ScrollFrame", nil, parent)
  sf:SetPoint("TOPLEFT", PAD, top)
  sf:SetPoint("BOTTOMRIGHT", -PAD - 8, bottom)
  local content = CreateFrame("Frame", nil, sf)
  content:SetSize(10, 10)
  sf:SetScrollChild(content)
  local track = parent:CreateTexture(nil, "ARTWORK")
  track:SetWidth(3)
  track:SetPoint("TOPLEFT", sf, "TOPRIGHT", 5, 0); track:SetPoint("BOTTOMLEFT", sf, "BOTTOMRIGHT", 5, 0)
  Solid(track, { 1, 1, 1, 0.05 })
  local thumb = parent:CreateTexture(nil, "OVERLAY")
  thumb:SetWidth(3)
  Solid(thumb, { 1, 1, 1, 0.28 })
  local function maxScroll() return math.max(0, content:GetHeight() - sf:GetHeight()) end
  local function update()
    local max, viewH = maxScroll(), sf:GetHeight()
    local cur = math.min(sf:GetVerticalScroll(), max)
    sf:SetVerticalScroll(cur)
    if max <= 0 then thumb:Hide(); track:Hide(); return end
    track:Show(); thumb:Show()
    local th = math.max(24, viewH * viewH / content:GetHeight())
    thumb:SetHeight(th)
    thumb:ClearAllPoints()
    thumb:SetPoint("TOP", track, "TOP", 0, -(viewH - th) * (cur / max))
  end
  sf:EnableMouseWheel(true)
  sf:SetScript("OnMouseWheel", function(self, delta)
    self:SetVerticalScroll(math.min(maxScroll(), math.max(0, self:GetVerticalScroll() - delta * step * 3)))
    update()
  end)
  sf:SetScript("OnSizeChanged", function(_, w) content:SetWidth(w); update() end)
  return sf, content, update
end

local function SetBG(r, c, a)
  Solid(r.bg, c, a)
  r.bg:Show()
end

-- ---------------------------------------------------------------------------
-- Main window
-- ---------------------------------------------------------------------------
local f = MakeWindow("CraftsmansWritsHelperFrame", WIDTH, HEIGHT, "Craftsman's Writs Helper")
f:SetPoint("CENTER")
f:SetScript("OnDragStop", function(self)
  self:StopMovingOrSizing()
  local p, _, rp, x, y = self:GetPoint()
  DB.point = { p, "UIParent", rp, x, y }
end)
tinsert(UISpecialFrames, "CraftsmansWritsHelperFrame")

local scanBtn = FlatButton(f, 100, 22, "Scan prices")
scanBtn:SetPoint("TOPLEFT", PAD, -42)
scanBtn:SetScript("OnClick", SafeFn(function() addon:ScanAll() end))
addon.scanBtn = scanBtn

local function CycleButton(width, label, list, field)
  local b = FlatButton(f, width, 22, "")
  local function update() b:SetText(MUTED .. label .. "|r  " .. ((DB and DB[field]) or list[1])) end
  b:SetScript("OnClick", function(_, button)
    local cur, idx = DB[field] or list[1], 1
    for i, v in ipairs(list) do if v == cur then idx = i end end
    idx = (button == "RightButton") and ((idx - 2) % #list + 1) or (idx % #list + 1)
    DB[field] = list[idx]
    update(); addon:Refresh()
  end)
  b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  b.update = update
  update()
  return b
end
local showBtn = CycleButton(130, "Show", SHOWS, "filterShow")
showBtn:SetPoint("TOPRIGHT", -PAD, -42)
local sortBtn = CycleButton(110, "Sort", SORTS, "sortBy")
sortBtn:SetPoint("RIGHT", showBtn, "LEFT", -6, 0)
local expandBtn = FlatButton(f, 90, 22, "Collapse all")
expandBtn:SetPoint("RIGHT", sortBtn, "LEFT", -6, 0)
expandBtn:SetScript("OnClick", function()
  addon.allCollapsed = not addon.allCollapsed
  for _, w in ipairs(DB.writs) do DB.collapsed[w.key] = addon.allCollapsed end
  expandBtn:SetText(addon.allCollapsed and "Expand all" or "Collapse all")
  addon:Refresh()
end)
addon.filterButtons = { showBtn, sortBtn }

local totalLabel = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
totalLabel:SetPoint("LEFT", scanBtn, "RIGHT", 16, 0)
totalLabel:SetTextColor(unpack(C.muted))
totalLabel:SetText("EST. PROFIT")
local totalText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightLarge")
totalText:SetPoint("LEFT", totalLabel, "RIGHT", 8, 0)

local headerY = -76
local function Header(text, x, w, justify)
  local fs = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  fs:SetPoint("TOPLEFT", PAD + x, headerY); fs:SetWidth(w); fs:SetJustifyH(justify or "LEFT")
  fs:SetText(text:upper())
  fs:SetTextColor(unpack(C.muted))
end
Header("Writ / item", NAME_X, NAME_W)
Header("Need (have)", QTY_X, QTY_W, "CENTER")
Header("Cost", COST_X, COST_W, "RIGHT")
local hline = f:CreateTexture(nil, "BORDER")
hline:SetPoint("TOPLEFT", PAD, headerY - 16); hline:SetPoint("TOPRIGHT", -PAD, headerY - 16); hline:SetHeight(1)
Solid(hline, C.border)

local status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
status:SetPoint("BOTTOMLEFT", PAD, 10); status:SetPoint("BOTTOMRIGHT", -PAD, 10)
status:SetJustifyH("LEFT")
status:SetTextColor(unpack(C.muted))
function addon:SetStatus(t) status:SetText(t) end

-- Scan progress bar: a sliding block until the total is known, then a fill.
local pbar = CreateFrame("Frame", nil, f)
pbar:SetPoint("BOTTOMLEFT", PAD, 30); pbar:SetPoint("BOTTOMRIGHT", -PAD, 30); pbar:SetHeight(3)
local pTrack = pbar:CreateTexture(nil, "BACKGROUND"); pTrack:SetAllPoints(); Solid(pTrack, { 1, 1, 1, 0.06 })
local pFill = pbar:CreateTexture(nil, "ARTWORK"); pFill:SetPoint("TOPLEFT"); pFill:SetPoint("BOTTOMLEFT")
Solid(pFill, C.accent, 0.9)
local pGlow = pbar:CreateTexture(nil, "OVERLAY"); pGlow:SetHeight(3); pGlow:SetBlendMode("ADD")
Solid(pGlow, { 1, 1, 1, 0.55 })
local pCount = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
pCount:SetPoint("BOTTOMRIGHT", -PAD, 10); pCount:SetJustifyH("RIGHT"); pCount:SetTextColor(unpack(C.muted))
status:SetPoint("BOTTOMRIGHT", pCount, "BOTTOMLEFT", -10, 0)
pbar:Hide()

local pShown, pFrac, pClock, pFade = 0, 0, 0, nil
pbar:SetScript("OnUpdate", function(self, elapsed)
  pClock = pClock + elapsed
  local width = self:GetWidth()
  if width <= 0 then return end
  local done, total = addon.ScanProgress()
  if pFade then
    -- scan ended: fill, then fade out
    pShown = pShown + (1 - pShown) * math.min(1, elapsed * 8)
    pFill:SetWidth(math.max(1, width * pShown)); pFill:Show(); pGlow:Hide()
    pFade = pFade - elapsed
    self:SetAlpha(math.max(0, math.min(1, pFade / 0.6)))
    if pFade <= 0 then pFade = nil; self:Hide() end
    return
  end
  if not done then
    pFade = 1.2
    pCount:SetText("")
    return
  end
  self:SetAlpha(1)
  if not total or total == 0 then
    local bw = width * 0.22
    local x = (math.sin(pClock * 2.2) * 0.5 + 0.5) * (width - bw)
    pFill:Hide()
    pGlow:ClearAllPoints(); pGlow:SetPoint("LEFT", self, "LEFT", x, 0); pGlow:SetWidth(bw)
    pGlow:SetVertexColor(C.accent[1], C.accent[2], C.accent[3]); pGlow:SetAlpha(0.9); pGlow:Show()
    pCount:SetText("finding writs...")
    pShown = 0
    return
  end
  pFrac = done / total
  pShown = pShown + (pFrac - pShown) * math.min(1, elapsed * 6)
  local fw = math.max(1, width * pShown)
  pFill:SetWidth(fw); pFill:Show()
  local gw = math.min(60, fw)
  local gx = ((pClock * 120) % (fw + gw)) - gw
  pGlow:ClearAllPoints(); pGlow:SetPoint("LEFT", self, "LEFT", math.max(0, gx), 0)
  pGlow:SetWidth(math.max(1, math.min(gw, fw - math.max(0, gx), gx + gw)))
  pGlow:SetVertexColor(1, 1, 1); pGlow:SetAlpha(0.35); pGlow:Show()
  pCount:SetText(("%d / %d"):format(done, total))
end)

function addon:UpdateScanUI()
  if addon.scanning then
    pFade = nil
    if not pbar:IsShown() then pShown, pClock = 0, 0; pbar:SetAlpha(1); pbar:Show() end
  end
  if addon.scanBtn then addon.scanBtn:SetText(addon.scanning and "Stop scan" or "Scan prices") end
end

local _, content, updateScroll = MakeScroll(f, headerY - 22, 38, ROW_H)

local rows = {}
local function GetRow(i)
  if rows[i] then return rows[i] end
  local r = CreateFrame("Frame", nil, content)
  r:SetHeight(ROW_H)
  r:SetPoint("TOPLEFT", content, "TOPLEFT", 0, -(i - 1) * ROW_H)
  r:SetPoint("RIGHT", content, "RIGHT")
  r.bg = r:CreateTexture(nil, "BACKGROUND")
  r.bg:SetAllPoints()
  r.hl = r:CreateTexture(nil, "BACKGROUND", nil, 1)
  r.hl:SetAllPoints(); Solid(r.hl, C.hover); r.hl:Hide()
  r.stripe = r:CreateTexture(nil, "ARTWORK")
  r.stripe:SetPoint("TOPLEFT"); r.stripe:SetPoint("BOTTOMLEFT"); r.stripe:SetWidth(3)
  r.line = r:CreateTexture(nil, "BORDER")
  r.line:SetPoint("BOTTOMLEFT"); r.line:SetPoint("BOTTOMRIGHT"); r.line:SetHeight(1)
  r.icon = r:CreateTexture(nil, "ARTWORK")
  r.icon:SetSize(16, 16); r.icon:SetPoint("LEFT", NAME_X, 0)
  r.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  r.name = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  r.name:SetPoint("LEFT", NAME_X, 0); r.name:SetWidth(NAME_W); r.name:SetJustifyH("LEFT")
  r.name:SetWordWrap(false)
  r.qty = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  r.qty:SetPoint("LEFT", QTY_X, 0); r.qty:SetWidth(QTY_W); r.qty:SetJustifyH("CENTER")
  r.cost = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  r.cost:SetPoint("LEFT", COST_X, 0); r.cost:SetWidth(COST_W); r.cost:SetJustifyH("RIGHT")
  r.summary = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  r.summary:SetPoint("LEFT", QTY_X - 40, 0); r.summary:SetPoint("RIGHT", -8, 0); r.summary:SetJustifyH("RIGHT")
  r.buy = FlatButton(r, 60, 18, "Buy")
  r.buy:SetPoint("LEFT", BUY_X, 0)
  r.buy:HookScript("OnEnter", function() r.hl:Show() end)
  r.buy:HookScript("OnLeave", function() r.hl:Hide() end)
  r.check = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  r.check:SetPoint("LEFT", r.buy, "RIGHT", 8, 0); r.check:SetWidth(50); r.check:SetJustifyH("LEFT")
  r:EnableMouse(true)
  r:SetScript("OnMouseUp", function(self) if self.onClick then self.onClick() end end)
  r:SetScript("OnEnter", function(self)
    if self.hoverable then self.hl:Show() end
    if not self.itemID and not self.tip then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if self.itemID then GameTooltip:SetHyperlink("item:" .. self.itemID)
    else GameTooltip:SetText(self.tip, 1, 1, 1, 1, true) end
    local b = self.boughtInfo
    if b then
      GameTooltip:AddLine(("Bought %d time(s), last %s for %s"):format(
        b.n, date("%Y-%m-%d %H:%M", b.t), Money(b.cost)), 0.3, 0.85, 0.45)
    end
    GameTooltip:Show()
  end)
  r:SetScript("OnLeave", function(self) self.hl:Hide(); GameTooltip:Hide() end)
  rows[i] = r
  return r
end

local function ClearRow(r)
  r.itemID, r.boughtInfo, r.tip, r.onClick, r.hoverable = nil, nil, nil, nil, true
  r.bg:Hide(); r.hl:Hide(); r.stripe:Hide(); r.line:Hide()
  r.icon:Hide(); r.qty:Hide(); r.cost:Hide(); r.buy:Hide(); r.check:Hide(); r.summary:Hide()
  r.name:SetFontObject(GameFontHighlight); r.summary:SetFontObject(GameFontHighlightSmall)
  r.name:ClearAllPoints(); r.name:SetPoint("LEFT", NAME_X, 0)
  r.name:SetText(""); r.summary:SetText("")
  r:SetAlpha(1)
  r.buy:SetText("Buy")
  local fs = r.buy:GetFontString()
  if fs then fs:SetTextColor(1, 1, 1) end
  r:Show()
end

local function BagCount(id) return id and (GetItemCount(id, false) or 0) or 0 end

-- Use the writ item; QUEST_DETAIL then accepts the quest.
function addon:AcceptWrit(w)
  local use = C_Container.UseContainerItem or UseContainerItem
  for bag = 0, (NUM_BAG_SLOTS or 4) do
    for slot = 1, (GetNumSlots(bag) or 0) do
      if GetSlotItemID(bag, slot) == w.writItemID then
        addon.accepting = { questID = w.questID, name = w.name, untilT = GetTime() + 5 }
        use(bag, slot)
        return
      end
    end
  end
  Print("Couldn't find " .. (w.name or "the writ") .. " in your bags.")
end

local function SetItemLine(r, w, id, name, qty, isWritItem)
  ClearRow(r)
  local writKey = w.key
  local accepted = isWritItem and inLog[w.key]
  local have = Have(id)
  local need = accepted and 0 or math.max(qty - have, 0)
  local cost, complete = CostFor(id, need)
  r.itemID = id
  r.icon:ClearAllPoints(); r.icon:SetPoint("LEFT", NAME_X + 14, 0)
  r.icon:SetTexture((id and GetItemIcon(id)) or "Interface\\Icons\\INV_Misc_QuestionMark"); r.icon:Show()
  r.name:ClearAllPoints(); r.name:SetPoint("LEFT", NAME_X + 36, 0)
  r.name:SetFontObject(GameFontHighlightSmall)
  r.name:SetText((isWritItem and (MUTED .. "Writ  |r") or "") .. ItemName(id, name))
  local mail = InMail(id)
  if accepted then
    r.qty:SetText(MUTED .. "-|r")
  else
    r.qty:SetText(("%d " .. MUTED .. "(%d)|r"):format(need, have) .. (mail > 0 and ("  |cff7fb2ff" .. mail .. " mail|r") or ""))
  end
  r.qty:Show(); r.cost:Show(); r.buy:Show()
  r.buy:SetScript("OnClick", SafeFn(function() addon:Buy(writKey, id, need) end))

  if isWritItem and not accepted and BagCount(id) > 0 then
    r.cost:SetText(ACCENT .. "in bags|r")
    r.buy:SetText("Accept")
    r.buy:Enable()
    r.buy:SetScript("OnClick", SafeFn(function() addon:AcceptWrit(w) end))
    return
  end

  if accepted then
    r.cost:SetText(GOOD .. "accepted|r")
  elseif need == 0 then
    r.cost:SetText(BagCount(id) >= qty and (GOOD .. "have|r") or "|cff7fb2ffin mail|r")
  elseif addon.ScanState(id) == "scanning" then
    r.cost:SetText(ACCENT .. "checking...|r")
  elseif addon.ScanState(id) == "queued" then
    r.cost:SetText(MUTED .. "queued|r")
  elseif not id then
    r.cost:SetText(MUTED .. "scan to find|r")
  elseif prices[id] and #prices[id].listings == 0 then
    r.cost:SetText(BAD .. "not on AH|r")
  else
    r.cost:SetText(Money(cost) .. ((cost and not complete) and (" " .. ACCENT .. "partial|r") or ""))
  end
  if id and need > 0 and prices[id] and #prices[id].listings > 0 then r.buy:Enable() else r.buy:Disable() end
  if accepted or need == 0 then r.buy:Hide() end
  local b = id and DB.bought[BoughtKey(writKey, id)]
  r.boughtInfo = b
  r.check:SetText(b and (GOOD .. "bought" .. (b.n > 1 and (" x" .. b.n) or "") .. "|r") or "")
  r.check:Show()
end

local function WritNeeded(w)
  return w.writItemID and not inLog[w.key] and Have(w.writItemID) == 0
end

local function AnythingMissing(w)
  if WritNeeded(w) then return true end
  for _, r in ipairs(w.reagents) do
    if math.max(r.qty - Have(r.id), 0) > 0 then return true end
  end
  return false
end

-- Returns cost, profit, complete, reward
local function WritSummary(w)
  local total, complete = 0, w.learned and #w.reagents > 0
  local function add(id, qty)
    local need = math.max(qty - Have(id), 0)
    local c, ok = CostFor(id, need)
    if not ok then complete = false end
    total = total + (c or 0)
  end
  if WritNeeded(w) then add(w.writItemID, 1) end
  for _, r in ipairs(w.reagents) do add(r.id, r.qty) end
  local reward = RewardOf(w)
  if not reward then complete = false end
  return total, reward and (reward - total) or nil, complete, reward
end

local function WritScanState(w)
  local st = addon.ScanState(w.writItemID)
  for _, r in ipairs(w.reagents) do
    local x = addon.ScanState(r.id)
    if x == "scanning" then return x end
    st = st or x
  end
  return st
end

local function IsProfitable(e) return not e.done and e.complete and e.profit and e.profit > 0 end

local function DoRefresh()
  if not f:IsShown() or not DB then return end
  for _, b in ipairs(addon.filterButtons or {}) do b.update() end
  addon:UpdateScanUI()
  local list = {}
  for i, w in ipairs(DB.writs) do
    w.reagents = w.reagents or {}
    if w.writItemID and (not w.name or w.name:find("^item:")) then w.name = ItemName(w.writItemID) end
    local cost, profit, complete, reward = WritSummary(w)
    local done = IsDone(w)
    local rank = done and 4 or (complete and 1 or (w.learned and 2 or 3))
    local show = DB.filterShow or "Not done"
    local e = { w = w, idx = i, cost = cost, profit = profit, complete = complete, reward = reward, rank = rank, done = done }
    local visible = show == "All" or (show == "Not done" and not done)
      or (show == "Profitable" and IsProfitable(e))
      or (show == "Owned" and Owned(w)) or (show == "Done" and done)
    if visible then list[#list + 1] = e end
  end
  local sortBy = DB.sortBy or "Profit"
  table.sort(list, function(a, b)
    if sortBy == "Zone" then
      local za, zb = a.w.zone or "~", b.w.zone or "~"
      if za ~= zb then return za < zb end
      local na, nb = a.w.npc or "", b.w.npc or ""
      if na ~= nb then return na < nb end
    elseif sortBy == "Name" then
      local na, nb = a.w.name or "", b.w.name or ""
      if na ~= nb then return na < nb end
    end
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.profit and b.profit and a.profit ~= b.profit then return a.profit > b.profit end
    return (a.w.name or "") < (b.w.name or "")
  end)

  local total, nProfit, zones = 0, 0, {}
  for _, e in ipairs(list) do
    local z = e.w.zone or "?"
    zones[z] = zones[z] or { count = 0, nProfit = 0, total = 0 }
    zones[z].count = zones[z].count + 1
    if IsProfitable(e) then
      total, nProfit = total + e.profit, nProfit + 1
      zones[z].nProfit, zones[z].total = zones[z].nProfit + 1, zones[z].total + e.profit
    end
  end
  totalText:SetText(GOOD .. Money(total) .. "|r  " .. MUTED .. nProfit .. " writ" .. (nProfit == 1 and "" or "s") .. "|r")

  local n = 0
  local lastZone
  for _, e in ipairs(list) do
    local w = e.w
    if sortBy == "Zone" and (w.zone or "?") ~= lastZone then
      if lastZone then n = n + 1; ClearRow(GetRow(n)); GetRow(n).hoverable = false end
      lastZone = w.zone or "?"
      local zs = zones[lastZone]
      n = n + 1
      local zr = GetRow(n)
      ClearRow(zr)
      zr.hoverable = false
      zr.name:ClearAllPoints(); zr.name:SetPoint("LEFT", 4, 0)
      zr.name:SetFontObject(GameFontNormal)
      zr.name:SetText(ACCENT .. ((lastZone == "" or lastZone == "?") and "UNKNOWN ZONE" or lastZone:upper()) .. "|r")
      zr.summary:SetText(MUTED .. zs.count .. " writs  " .. zs.nProfit .. " profitable|r   " .. GOOD .. Money(zs.total) .. "|r")
      zr.summary:Show()
      Solid(zr.line, C.accent, 0.35); zr.line:Show()
    end
    n = n + 1
    local r = GetRow(n)
    ClearRow(r)
    local state = e.done and "done"
      or ((w.learned and e.complete and e.profit) and (e.profit > 0 and "good" or "bad") or "unknown")
    SetBG(r, C.row)
    if state == "good" then Solid(r.stripe, C.good)
    elseif state == "bad" then Solid(r.stripe, C.bad)
    else Solid(r.stripe, C.muted, 0.5) end
    r.stripe:Show()

    -- open by default while something is missing
    local collapsed = DB.collapsed[w.key]
    if collapsed == nil then collapsed = e.done or not AnythingMissing(w) end
    r.onClick = function() DB.collapsed[w.key] = not collapsed; addon:Refresh() end

    local short = (w.name or "?"):gsub("^Craftsman's Writ:%s*", "")
    local meta = {}
    if w.rank then meta[#meta + 1] = w.rank end
    if sortBy ~= "Zone" and w.zone and w.zone ~= "" then meta[#meta + 1] = w.zone end
    local where = ""
    if inLog[w.key] then where = "  " .. GOOD .. "accepted|r"
    elseif BagCount(w.writItemID) > 0 then where = "  " .. ACCENT .. "in bags|r"
    elseif InMail(w.writItemID) > 0 then where = "  |cff7fb2ffin mail|r" end
    local nameColor = state == "done" and MUTED or "|cffffffff"
    r.name:SetText(("%s%s|r  %s%s|r%s"):format(MUTED .. (collapsed and "+ " or "- ") .. "|r" .. nameColor, short,
      MUTED, table.concat(meta, " / "), where))
    r.tip = "Click to fold or unfold." .. ((w.npc and w.npc ~= "") and ("\nHand in: " .. w.npc .. (w.zone and (", " .. w.zone) or ""))
      or (w.zone and ("\nHand in: " .. w.zone) or ""))

    local text
    if state == "done" then
      text = MUTED .. "done" .. (Owned(w) and " - you have one, sell it" or "") .. "|r"
    elseif not w.learned then
      text = MUTED .. "requirements unknown|r"
    elseif not e.complete then
      local ss = WritScanState(w)
      text = MUTED .. "reward " .. Money(e.reward) .. "   |r" .. (ss == "scanning" and (ACCENT .. "pricing...|r")
        or ss == "queued" and (MUTED .. "queued|r")
        or addon.scanning and (MUTED .. "waiting|r") or (MUTED .. "scan for prices|r"))
    else
      local pc = e.profit > 0 and GOOD or BAD
      text = ("%sreward|r %s   %scost|r %s   %s%s%s|r"):format(MUTED, Money(e.reward), MUTED, Money(e.cost),
        pc, e.profit > 0 and "+" or "-", Money(math.abs(e.profit)))
    end
    r.summary:SetText(text); r.summary:Show()
    if state == "done" then r:SetAlpha(0.5) end

    if not collapsed then
      for k = 0, #w.reagents do
        local id, nm, q, isWrit
        if k == 0 then
          if w.writItemID then id, q, isWrit = w.writItemID, 1, true end
        else
          id, nm, q = w.reagents[k].id, w.reagents[k].name, w.reagents[k].qty
        end
        if q then
          n = n + 1
          local row = GetRow(n)
          SetItemLine(row, w, id, nm, q, isWrit)
          if state == "done" then row:SetAlpha(0.4); row.buy:Disable()
          elseif state == "bad" then
            row:SetAlpha(0.6)
            local fs = row.buy:GetFontString()
            if fs then fs:SetTextColor(C.bad[1], C.bad[2], C.bad[3]) end
          end
        end
      end
    end
  end
  for i = n + 1, #rows do rows[i]:Hide() end
  content:SetHeight(math.max(n * ROW_H, 10))
  updateScroll()
  if n == 0 then addon:SetStatus("Nothing to show with this filter.") end
  if addon.RefreshMail then addon:RefreshMail() end
end

function addon:Refresh() Safe(DoRefresh) end

f:SetScript("OnShow", function() addon:Refresh() end)

function addon:Toggle()
  if f:IsShown() then f:Hide() else f:Show() end
end

-- ---------------------------------------------------------------------------
-- Mailbox panel
-- ---------------------------------------------------------------------------
local MP_ROW = 40
local mp = MakeWindow("CraftsmansWritsHelperMail", 420, 420, "Writ mail")
local takeAllBtn = FlatButton(mp, 150, 22, "Take all writ items")
takeAllBtn:SetPoint("TOPLEFT", PAD, -42)
local mpStatus = mp:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
mpStatus:SetPoint("BOTTOMLEFT", PAD, 10); mpStatus:SetPoint("BOTTOMRIGHT", -PAD, 10); mpStatus:SetJustifyH("LEFT")
mpStatus:SetTextColor(unpack(C.muted))
local _, mpContent, mpUpdate = MakeScroll(mp, -74, 30, MP_ROW)
local mpRows = {}

-- Inbox attachments, skipping COD mail.
local function MailAttachments()
  local out = {}
  if not GetInboxNumItems then return out end
  for i = 1, GetInboxNumItems() do
    local _, _, _, _, _, cod = GetInboxHeaderInfo(i)
    if not cod or cod == 0 then
      for j = 1, (ATTACHMENTS_MAX_RECEIVE or 16) do
        local id = IDFromLink(GetInboxItemLink and GetInboxItemLink(i, j))
        if id then
          local _, a, b, c = GetInboxItem(i, j)
          local count = (a == id) and c or b
          out[#out + 1] = { mail = i, slot = j, id = id, count = type(count) == "number" and count or 1 }
        end
      end
    end
  end
  return out
end

local taking
local function TakeNext()
  if not taking or not (MailFrame and MailFrame:IsShown()) then taking = nil; return end
  taking.steps = taking.steps + 1
  if taking.steps > 60 then taking = nil; mpStatus:SetText("Stopped."); return end
  for _, a in ipairs(MailAttachments()) do
    if taking.ids[a.id] then
      TakeInboxItem(a.mail, a.slot)
      mpStatus:SetText("Taking " .. ItemName(a.id) .. "...")
      C_Timer.After(0.8, SafeFn(TakeNext))
      return
    end
  end
  taking = nil
  mpStatus:SetText("Done.")
  addon:Refresh()
end

local function StartTaking(ids)
  if taking then return end
  taking = { ids = ids, steps = 0 }
  TakeNext()
end
function addon:StopTaking(reason) if taking then taking = nil; mpStatus:SetText(reason or "Stopped.") end end

local function WritIDs(w)
  local ids = {}
  if w.writItemID then ids[w.writItemID] = true end
  for _, r in ipairs(w.reagents) do if r.id then ids[r.id] = true end end
  return ids
end

function addon:RefreshMail()
  if not mp:IsShown() or not DB then return end
  local inMail = {}
  for _, a in ipairs(MailAttachments()) do inMail[a.id] = (inMail[a.id] or 0) + a.count end
  local all, n = {}, 0
  for _, w in ipairs(DB.writs) do
    if not IsDone(w) then
      local parts, any = {}, false
      if w.writItemID and inMail[w.writItemID] then parts[#parts + 1] = ACCENT .. "writ|r"; any = true end
      for _, r in ipairs(w.reagents) do
        if r.id and inMail[r.id] then
          parts[#parts + 1] = math.min(inMail[r.id], r.qty) .. "x " .. ItemName(r.id, r.name); any = true
        end
      end
      if any then
        n = n + 1
        local row = mpRows[n]
        if not row then
          row = CreateFrame("Frame", nil, mpContent)
          row:SetHeight(MP_ROW - 4)
          row:SetPoint("TOPLEFT", 0, -(n - 1) * MP_ROW)
          row:SetPoint("RIGHT", mpContent, "RIGHT")
          local bg = row:CreateTexture(nil, "BACKGROUND"); bg:SetAllPoints(); Solid(bg, C.row)
          row.name = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
          row.name:SetPoint("TOPLEFT", 10, -5); row.name:SetPoint("RIGHT", -80, 0); row.name:SetJustifyH("LEFT")
          row.name:SetWordWrap(false)
          row.items = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
          row.items:SetPoint("TOPLEFT", 10, -21); row.items:SetPoint("RIGHT", -80, 0); row.items:SetJustifyH("LEFT")
          row.items:SetWordWrap(false)
          row.items:SetTextColor(unpack(C.muted))
          row.take = FlatButton(row, 60, 20, "Take")
          row.take:SetPoint("RIGHT", -8, 0)
          mpRows[n] = row
        end
        local short = (w.name or "?"):gsub("^Craftsman's Writ:%s*", "")
        row.name:SetText(short .. (w.zone and ("  " .. MUTED .. w.zone .. "|r") or ""))
        row.items:SetText(table.concat(parts, ", "))
        local ids = WritIDs(w)
        for id in pairs(ids) do all[id] = true end
        row.take:SetScript("OnClick", function() StartTaking(ids) end)
        row:Show()
      end
    end
  end
  for i = n + 1, #mpRows do mpRows[i]:Hide() end
  mpContent:SetHeight(math.max(n * MP_ROW, 10))
  mpUpdate()
  takeAllBtn:SetScript("OnClick", function() StartTaking(all) end)
  if n == 0 then takeAllBtn:Disable() else takeAllBtn:Enable() end
  if not taking then mpStatus:SetText(n == 0 and "No writ items in your mail." or (n .. " writ(s) with items in your mail.")) end
end

mp:SetScript("OnShow", function() addon:RefreshMail() end)
function addon:ShowMailPanel(show)
  if show then
    mp:ClearAllPoints()
    local anchor = InboxFrame or MailFrame
    if anchor then mp:SetPoint("TOPLEFT", anchor, "TOPRIGHT", 4, 0) else mp:SetPoint("CENTER") end
    mp:Show()
  else
    taking = nil
    mp:Hide()
  end
end

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------
local ev = CreateFrame("Frame")
local function Reg(e) return (pcall(ev.RegisterEvent, ev, e)) end

for _, e in ipairs({
  "ADDON_LOADED", "PLAYER_LOGIN", "PLAYER_MONEY", "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED",
  "BAG_UPDATE_DELAYED", "GET_ITEM_INFO_RECEIVED", "UI_ERROR_MESSAGE", "CHAT_MSG_SYSTEM",
  "QUEST_LOG_UPDATE", "QUEST_ACCEPTED", "QUEST_TURNED_IN", "MAIL_INBOX_UPDATE", "MAIL_SHOW", "MAIL_CLOSED", "QUEST_DETAIL", "QUEST_PROGRESS", "QUEST_COMPLETE",
  -- modern AH
  "AUCTION_HOUSE_THROTTLED_SYSTEM_READY", "COMMODITY_SEARCH_RESULTS_UPDATED",
  "ITEM_SEARCH_RESULTS_UPDATED", "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED",
  "AUCTION_HOUSE_BROWSE_RESULTS_ADDED", "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE",
  "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED",
  -- legacy AH
  "AUCTION_ITEM_LIST_UPDATE",
}) do Reg(e) end
Reg("AUCTION_HOUSE_PURCHASE_COMPLETED")
Reg("AUCTION_HOUSE_SHOW_ERROR")

local function RefreshSoon() addon:RefreshSoon() end

local learnPending = false
local function LearnSoon()
  if learnPending or not DB then return end
  learnPending = true
  C_Timer.After(1, function() learnPending = false; Safe(function() addon:LearnAll() end) end)
end

local function DetectMode()
  if C_AuctionHouse and C_AuctionHouse.SendSearchQuery and C_AuctionHouse.MakeItemKey then
    return "modern"
  elseif QueryAuctionItems and GetAuctionItemInfo then
    return "legacy"
  end
end

local function OnEvent(_, event, ...)
  if event == "ADDON_LOADED" then
    if ... ~= ADDON then return end
    CraftsmansWritsHelperDB = CraftsmansWritsHelperDB or {}
    DB = CraftsmansWritsHelperDB
    DB.bought = DB.bought or {}
    DB.ids = DB.ids or {}
    DB.prices = DB.prices or {}
    prices = DB.prices
    writsOnAH = DB.writsOnAH
    DB.collapsed = DB.collapsed or {}
    DB.mail = DB.mail or {}       -- [itemID] = count in the mailbox when last read
    DB.pending = DB.pending or {} -- [itemID] = count bought since then
    DB.writs = DB.writs or {}
    DB.pouchSeen = DB.pouchSeen or {}     -- [rank] = { n, total, min, max }
    DB.pouchManual = DB.pouchManual or {} -- [rank] = copper
    DB.filterShow = DB.filterShow or "Not done"
    DB.sortBy = DB.sortBy or "Profit"
    for _, d in ipairs(ns.Defaults or {}) do
      local w = FindWrit({ itemID = d.writItemID, questID = d.questID, name = d.name }, true)
      w.name = d.name
      w.writItemID, w.questID = d.writItemID, d.questID
      w.rank, w.profession, w.npc, w.zone = d.rank, d.profession, d.npc, d.zone
      if not w.learnedInGame then w.reagents = CopyTable(d.reagents) end
      w.learned = true
      for _, r in ipairs(w.reagents) do RememberID(r.name, r.id) end
    end

  elseif event == "PLAYER_MONEY" then
    CheckMoney()

  elseif event == "PLAYER_LOGIN" then
    lastMoney = GetMoney()
    CheckPouches()
    C_Timer.After(3, LearnSoon)

  elseif event == "QUEST_LOG_UPDATE" or event == "QUEST_ACCEPTED" or event == "BAG_UPDATE_DELAYED" then
    if event == "BAG_UPDATE_DELAYED" then CheckPouches() end
    LearnSoon()

  elseif event == "QUEST_DETAIL" then
    OnQuestDetail()
    -- opened by the Accept button
    local a = addon.accepting
    if a and GetTime() < a.untilT then
      local qid = GetQuestID and GetQuestID()
      local title = GetTitleText and GetTitleText()
      if (qid and qid == a.questID) or (title and Core(title) == Core(a.name)) then
        addon.accepting = nil
        AcceptQuest()
      end
    end
    RefreshSoon()
  elseif event == "QUEST_PROGRESS" then
    OnQuestProgress(); RefreshSoon()
  elseif event == "QUEST_COMPLETE" then
    OnQuestComplete(); RefreshSoon()

  elseif event == "QUEST_TURNED_IN" then
    addon:ClearCompletedCache()
    RefreshSoon()
    C_Timer.After(2, function() addon:ClearCompletedCache(); addon:Refresh() end)

  elseif event == "AUCTION_HOUSE_SHOW" then
    ahOpen = true
    mode = DetectMode()
    local ahFrame = AuctionHouseFrame or AuctionFrame
    f:ClearAllPoints()
    if DB.point then f:SetPoint(unpack(DB.point))
    elseif ahFrame then f:SetPoint("TOPLEFT", ahFrame, "TOPRIGHT", 4, 0)
    else f:SetPoint("CENTER") end
    addon:LearnFromBags()
    f:Show()
    local newest
    for _, p in pairs(prices) do if p.time and (not newest or p.time > newest) then newest = p.time end end
    addon:SetStatus(not mode and "No AH API found!"
      or newest and ("Prices from %d min ago. Press Scan prices to update."):format(math.floor((time() - newest) / 60))
      or "Press Scan prices.")

  elseif event == "AUCTION_HOUSE_CLOSED" then
    ahOpen = false
    current = nil; wipe(queue); wipe(queued); legacy.waiting = nil; legacy.purpose = nil
    if pendingBuy and pendingBuy.commodity then C_AuctionHouse.CancelCommoditiesPurchase() end
    pendingBuy = nil
    addon.paused, addon.deferredBuy = false, nil
    addon.scanning = false
    StaticPopup_Hide("CWH_CONFIRM")
    f:Hide()

  elseif event == "AUCTION_ITEM_LIST_UPDATE" then
    if mode == "legacy" then Backend.legacy.OnListUpdate() end

  elseif event == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
    ProcessQueue()

  elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" or event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
    if mode == "modern" then Backend.modern.OnBrowse() end

  elseif event == "COMMODITY_SEARCH_RESULTS_UPDATED" then
    local id = ...
    if current and current.kind == "item" and id == current.id then
      Backend.modern.ReadCommodity(id); FinishCurrent()
    end

  elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
    local itemKey = ...
    if current and current.kind == "item" and itemKey and itemKey.itemID == current.id then
      Backend.modern.ReadItem(itemKey); FinishCurrent()
    end

  elseif event == "COMMODITY_PRICE_UPDATED" then
    local unit, total = ...
    local pb = pendingBuy
    if not (pb and pb.commodity) or pb.priced then return end
    pb.priced, pb.cost = true, total
    addon.paused = true
    local text = ("Buy %dx %s for %s\n(%s each)?"):format(pb.n, ItemName(pb.id), Money(total), Money(unit))
    if pb.expected and math.abs(pb.expected - total) >= 1 then
      text = text .. ("\n|cffffff00Price changed: the scan said %s.|r"):format(Money(pb.expected))
    end
    StaticPopup_Show("CWH_CONFIRM", text, nil, {
      accept = function()
        if pendingBuy ~= pb then return end
        pb.awaitConfirm = true
        C_AuctionHouse.ConfirmCommoditiesPurchase(pb.id, pb.n)
        addon:WatchPurchase(pb)
      end,
      cancel = function()
        if pendingBuy == pb then C_AuctionHouse.CancelCommoditiesPurchase(); addon:EndBuy() end
      end,
    })

  elseif event == "COMMODITY_PRICE_UNAVAILABLE" then
    if pendingBuy and pendingBuy.commodity then addon:BuyFailed(pendingBuy, "price unavailable") end

  elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
    if pendingBuy and pendingBuy.commodity then addon:BuySucceeded(pendingBuy) end

  elseif event == "COMMODITY_PURCHASE_FAILED" then
    if pendingBuy and pendingBuy.commodity then addon:BuyFailed(pendingBuy, "sold out at that price") end

  elseif event == "AUCTION_HOUSE_PURCHASE_COMPLETED" then
    local pb = pendingBuy
    if pb and not pb.commodity and pb.awaitConfirm then addon:BuySucceeded(pb) end

  elseif event == "AUCTION_HOUSE_SHOW_ERROR" then
    local pb = pendingBuy
    if pb and pb.awaitConfirm then addon:BuyFailed(pb, "Auction House error " .. tostring((...))) end

  elseif event == "CHAT_MSG_SYSTEM" then
    local msg = ...
    local pb = pendingBuy
    if pb and not pb.commodity and pb.awaitConfirm and msg then
      local won = ERR_AUCTION_WON_S and msg:find((ERR_AUCTION_WON_S:gsub("%%s", ".+")))
      if msg == ERR_AUCTION_BID_PLACED or won then addon:BuySucceeded(pb) end
    end

  elseif event == "UI_ERROR_MESSAGE" then
    local _, emsg = ...
    if emsg == ERR_INV_FULL or (...) == ERR_INV_FULL then addon:StopTaking("Your bags are full.") end
    local pb = pendingBuy
    if pb and pb.awaitConfirm and not pb.commodity then
      local a, b = ...
      addon:BuyFailed(pb, tostring(b or a))
    end

  elseif event == "MAIL_INBOX_UPDATE" then
    ReadInbox(); RefreshSoon()
    C_Timer.After(0.3, function() Safe(function() addon:RefreshMail() end) end)

  elseif event == "MAIL_SHOW" then
    addon:ShowMailPanel(true)

  elseif event == "MAIL_CLOSED" then
    addon:ShowMailPanel(false)

  elseif event == "GET_ITEM_INFO_RECEIVED" then
    RefreshSoon()
  end
end
ev:SetScript("OnEvent", function(...) Safe(OnEvent, ...) end)

-- ---------------------------------------------------------------------------
-- Slash commands
-- ---------------------------------------------------------------------------
local HELP = {
  "/writs - show or hide the overview",
  "/writs list - list known writs with their numbers",
  "/writs pouch - show Coin Pouch values; /writs pouch <rank> <gold|auto> to change",
  "/writs reward <#> <gold> - set the reward of one writ (overrides learned value)",
  "/writs reagent <#> <qty> <item link or id> - add/fix a reagent by hand",
  "/writs unreagent <#> <item link or id> - remove a reagent",
  "/writs add <reward gold> <name> - add a writ by hand",
  "/writs del <#> - forget a writ",
  "/writs learn - re-read bags and quest log now",
  "/writs clearbought - clear all bought flags",
  "/writs debug - show state and the recent log",
}

local function GetWrit(i)
  local w = DB.writs[tonumber(i or "")]
  if not w then Say("No writ #" .. tostring(i) .. ". See /writs list.") end
  return w
end

local function Slash(msg)
  local cmd, rest = (msg or ""):match("^%s*(%S*)%s*(.-)%s*$")
  cmd = cmd:lower()

  if cmd == "" then
    addon:Toggle()
  elseif cmd == "help" then
    for _, l in ipairs(HELP) do Say(l) end
  elseif cmd == "debug" then
    local _, build, _, iface = GetBuildInfo()
    Say(("Build %s, interface %s"):format(tostring(build), tostring(iface)))
    Say("C_AuctionHouse.SendSearchQuery: " .. tostring(C_AuctionHouse and C_AuctionHouse.SendSearchQuery ~= nil))
    Say("QueryAuctionItems: " .. tostring(QueryAuctionItems ~= nil))
    Say(("AH open: %s, mode: %s, task: %s, queue: %d, pending buy: %s"):format(
      tostring(ahOpen), tostring(mode or DetectMode()), current and TaskKey(current) or "none",
      #queue, tostring(pendingBuy ~= nil)))
    local done = 0
    for _, w in ipairs(DB.writs) do if IsDone(w) then done = done + 1 end end
    Say(("Writs known: %d (%d already done on this character), rows drawn: %d"):format(#DB.writs, done, #rows))
    Say("Recent log:")
    for k = math.max(1, #logLines - 40), #logLines do Say("  " .. logLines[k]) end
  elseif cmd == "list" then
    for i, w in ipairs(DB.writs) do Say(("#%d %s"):format(i, Describe(w))) end
    if #DB.writs == 0 then Say("No writs known yet.") end
  elseif cmd == "learn" then
    addon:LearnAll(); Say("Done.")
  elseif cmd == "pouch" then
    local rank, val = rest:match("^(%a+)%s*(%S*)$")
    rank = rank and (rank:sub(1, 1):upper() .. rank:sub(2):lower())
    if not rank or not POUCHES[rank] then
      for _, r in ipairs({ "Journeyman", "Expert", "Artisan" }) do
        local v, src = PouchValue(r)
        Say(("%s pouch: %s (%s)"):format(r, Money(v), src))
      end
      Say("Usage: /writs pouch <journeyman|expert|artisan> <gold|auto>")
    elseif val == "auto" or val == "" then
      DB.pouchManual[rank] = nil
      Say(rank .. " pouch value: automatic (average of opened pouches, else the guide's maximum).")
    elseif tonumber(val) then
      DB.pouchManual[rank] = tonumber(val) * 10000
      Say(rank .. " pouch value set to " .. Money(DB.pouchManual[rank]) .. ".")
    end
  elseif cmd == "add" then
    local gold, name = rest:match("^([%d%.]+)%s+(.+)$")
    if not gold then Say("Usage: /writs add <reward gold> <name>") return end
    local w = FindWrit({ name = name }, true)
    w.rewardGold = tonumber(gold)
    Say(("Added #%d %s."):format(#DB.writs, name))
  elseif cmd == "reagent" then
    local i, qty, link = rest:match("^(%d+)%s+(%d+)%s+(.+)$")
    local w = GetWrit(i); if not w then return end
    local id = IDFromLink(link)
    if not id then Say("Usage: /writs reagent <#> <qty> <item link or id>") return end
    w.learned = true
    for _, r in ipairs(w.reagents) do
      if r.id == id then r.qty = tonumber(qty); addon:Refresh(); Say("Updated quantity.") return end
    end
    table.insert(w.reagents, { id = id, name = GetItemInfo(id), qty = tonumber(qty) })
    Say(("Added %dx %s to %s."):format(qty, ItemName(id), w.name))
  elseif cmd == "unreagent" then
    local i, link = rest:match("^(%d+)%s+(.+)$")
    local w = GetWrit(i); if not w then return end
    local id = IDFromLink(link)
    for k, r in ipairs(w.reagents) do
      if r.id == id then table.remove(w.reagents, k); Say("Removed.") break end
    end
  elseif cmd == "reward" then
    local i, gold = rest:match("^(%d+)%s+([%d%.]+)$")
    local w = GetWrit(i); if not w then return end
    w.rewardGold = tonumber(gold)
    Say("Reward set to " .. Money(w.rewardGold * 10000) .. ".")
  elseif cmd == "del" then
    local w = GetWrit(rest); if not w then return end
    table.remove(DB.writs, tonumber(rest))
    Say("Forgot " .. w.name .. ".")
  elseif cmd == "clearbought" then
    wipe(DB.bought); Say("Bought flags cleared.")
  else
    for _, l in ipairs(HELP) do Say(l) end
  end
  addon:Refresh()
end

SLASH_CRAFTSMANSWRITSHELPER1, SLASH_CRAFTSMANSWRITSHELPER2 = "/writs", "/cwh"
SlashCmdList.CRAFTSMANSWRITSHELPER = function(msg) Safe(Slash, msg) end
