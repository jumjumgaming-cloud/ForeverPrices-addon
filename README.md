# ForeverPrices

An auction house helper addon for **WoW Forever**: prices in item tooltips for both the Faction AH and the Neutral AH, what a vendor pays, where an item sells best, the best flips between the two AHs, and what your own trading has made.

## Download

**[Download ForeverPrices-addon.zip](https://github.com/jumjumgaming-cloud/ForeverPrices-addon/raw/main/ForeverPrices-addon.zip)** (always the newest version)

## Install

1. Close WoW.
2. Unzip the file. You get a folder called `ForeverPrices`.
3. Put that folder in your game's AddOns folder: `World of Warcraft\_forever_\Interface\AddOns\`
   (so you end up with `...\Interface\AddOns\ForeverPrices\ForeverPrices.toc`).
4. Start WoW. On the character screen, click **AddOns** and make sure ForeverPrices is ticked.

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

Download the zip again and replace the `ForeverPrices` folder (with WoW closed). Your prices and history are kept: they're saved in `WTF\Account\...\SavedVariables`, not in the addon folder.

---

Drop chances (`Drops.lua`) come from the [CMaNGOS Classic database](https://github.com/cmangos/classic-db) (GPLv3).
