# ForeverPrices

An auction house helper addon for **WoW Forever**: prices in item tooltips for both the Faction AH and the Neutral AH, what a vendor pays, where an item sells best, the best flips between the two AHs, and what your own trading has made.

## Download

**[Download ForeverPrices-addon.zip](https://github.com/jumjumgaming-cloud/ForeverPrices-addon/raw/main/ForeverPrices-addon.zip)** (always the newest version)

## Install

1. Unzip the file.
2. Double-click **Install ForeverPrices.bat**. It finds WoW Forever (or asks you to pick its `_forever_` folder), puts ForeverPrices in `Interface\AddOns`, and turns on auto-update.
3. Start WoW (or type `/reload`). On the character screen, under **AddOns**, ForeverPrices should be ticked.

That's all: no account, nothing to sign in to. New versions install by themselves (checked every 15 minutes), and the game tells you in chat: *A new update is available. Type /reload to get the new version.*

If Windows warns about the file the first time, choose *More info* then *Run anyway*.

## First time

- Open an auction house and press **FP Full Scan**. Keep the AH open until the bar is done (a few seconds on the Neutral AH, up to a minute on the Faction AH).
- The game allows one full scan every 15 minutes. **FP Quick Scan** works any time.
- Scan both the Faction AH (your city) and the Neutral AH (Booty Bay, Gadgetzan, Everlook): most of the tips compare the two.

## What you get

- **Item tooltips:** what it sells for on each AH, what a vendor pays, and where it's best sold.
- **Top Sellers** tab in the AH: what sells most, the best flips between the two AHs, and *Sort: sell to vendor* (things that cost less on the AH than a vendor pays).
- **Sell page:** a list of your bags with a price for each item, and a suggested price.
- **FP Flip profit:** what you made from buying and selling.
- Type `/fp` for all commands. *Simple mode* (on by default) keeps things short; hold Shift on a tooltip for the details.

## Updating

Nothing to do: it's automatic. In the `ForeverPrices` folder (inside `Interface\AddOns`) you'll also find:

- **Update ForeverPrices.bat** - check for a new version right now.
- **Turn off auto-update.bat** / **Turn on auto-update.bat** - stop or restart the automatic checks.

The updater only downloads from this page and only changes the `ForeverPrices` folder. Your prices and history are kept: they're saved in `WTF\Account\...\SavedVariables`, not in the addon folder. To stop the *new update* chat message: `/fp updates off`.

---

Drop chances (`Drops.lua`) come from the [CMaNGOS Classic database](https://github.com/cmangos/classic-db) (GPLv3).
