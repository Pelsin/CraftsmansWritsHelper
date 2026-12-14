std = "lua51"
max_line_length = false
unused_args = false
exclude_files = { ".release/" }

globals = {
  "CraftsmansWritsHelper",
  "CraftsmansWritsHelperDB",
  "SLASH_CRAFTSMANSWRITSHELPER1",
  "SLASH_CRAFTSMANSWRITSHELPER2",
  "SlashCmdList",
  "StaticPopupDialogs",
}

read_globals = {
  -- Lua extensions
  "date", "time", "debugstack", "tinsert", "wipe", "CopyTable", "Mixin",

  -- namespaces
  "C_AuctionHouse", "C_Container", "C_CurrencyInfo", "C_Item", "C_QuestLog", "C_Timer", "Enum",

  -- frames and UI
  "AuctionFrame", "AuctionHouseFrame", "BackdropTemplateMixin", "CreateFrame", "DEFAULT_CHAT_FRAME",
  "GameFontHighlight", "GameFontHighlightSmall", "GameFontNormal", "GameTooltip",
  "InboxFrame", "MailFrame", "StaticPopup_Hide", "StaticPopup_Show", "UIParent", "UISpecialFrames",

  -- constants
  "ATTACHMENTS_MAX_RECEIVE", "ERR_AUCTION_BID_PLACED", "ERR_AUCTION_WON_S", "ERR_INV_FULL",
  "NO", "NUM_BAG_SLOTS", "YES",

  -- API
  "AcceptQuest", "CanSendAuctionQuery", "GetAuctionItemInfo", "GetBuildInfo", "GetCoinTextureString",
  "GetContainerItemID", "GetContainerItemQuestInfo", "GetContainerNumSlots",
  "GetInboxHeaderInfo", "GetInboxItem", "GetInboxItemLink", "GetInboxNumItems",
  "GetItemCount", "GetItemIcon", "GetItemInfo", "GetMoney", "GetNumAuctionItems",
  "GetNumQuestItems", "GetNumQuestLeaderBoards", "GetNumQuestLogEntries", "GetNumQuestLogRewards",
  "GetNumQuestRewards", "GetQuestID", "GetQuestItemInfo", "GetQuestItemLink", "GetQuestLogLeaderBoard",
  "GetQuestLogRewardInfo", "GetQuestLogRewardMoney", "GetQuestLogSelection", "GetQuestLogTitle",
  "GetQuestsCompleted", "GetRewardMoney", "GetTime", "GetTitleText", "IsQuestFlaggedCompleted",
  "PlaceAuctionBid", "QueryAuctionItems", "SelectQuestLogEntry", "TakeInboxItem", "UnitName",
  "UseContainerItem",
}
