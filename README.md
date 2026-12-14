# Craftsman's Writs Helper

<img src="media/logo.png" width="96" align="right">

World of Warcraft Forever addon. Lists every Craftsman's Writ and checks Auction House prices to show which writs are worth doing.

- Shows each writ with its required items, reward, cost and profit
- Green / red marker for profitable / unprofitable writs
- Estimated total profit, overall and per zone
- Buy button per item, never buys more than needed
- Re-checks the price if a buy fails or the price changed
- Tracks bought items, including ones still in the mailbox
- Detects writs you've already turned in
- Accept button for writs in your bags
- Mailbox panel with Take buttons for writ items
- Sort by profit, zone or name; filter by not done, profitable, owned, done
- Collapsible rows, open while items are missing
- Live scan results with a progress bar

## Install

Download the latest zip from [Releases](../../releases) and extract it into `World of Warcraft/_forever_/Interface/AddOns/`.

## Usage

Open the Auction House and press **Scan prices**.

| Command | |
|---|---|
| `/writs` | Show or hide the window |
| `/writs list` | List known writs |
| `/writs pouch <rank> <gold\|auto>` | Set Coin Pouch value |
| `/writs reward <#> <gold>` | Set a writ's reward |
| `/writs debug` | Show state and the recent log |
| `/writs help` | All commands |

## License

MIT
