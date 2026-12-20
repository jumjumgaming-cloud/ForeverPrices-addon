ForeverPrices - auction house helper for WoW Forever
=====================================================

INSTALL
1. Unzip the file.
2. Double-click "Install ForeverPrices.bat" (next to this folder in the zip). It finds WoW Forever
   (or asks you to pick its _forever_ folder), puts ForeverPrices in Interface\AddOns and turns on
   auto-update. No account, nothing to sign in to.
3. Start WoW (or type /reload). On the character screen, under AddOns, ForeverPrices should be ticked.
If Windows warns the first time, choose "More info" and then "Run anyway".

FIRST TIME
- Open an auction house and press "FP Full Scan". Keep the AH open until the bar is done
  (a few seconds on the Neutral AH, up to a minute on the Faction AH).
- The game allows one full scan every 15 minutes. "FP Quick Scan" works any time.
- Scan both the Faction AH (your city) and the Neutral AH (Booty Bay, Gadgetzan, Everlook):
  most of the tips compare the two.

WHAT YOU GET
- Item tooltips: what it sells for on each AH, what a vendor pays, and where it's best sold.
- Top Sellers tab in the AH: what sells most, the best flips between the two AHs, and
  "Sort: sell to vendor" - things that cost less on the AH than a vendor pays.
- Sell page: a list of your bags with a price for each item, and a suggested price.
- FP Flip profit: what you made from buying and selling.
- Type /fp for all commands. "Simple mode" (on by default) keeps things short; hold Shift
  on a tooltip for the details.

UPDATING
Automatic: checked every 15 minutes; the game then says in chat "A new update is available.
Type /reload to get the new version." In this folder:
- "Update ForeverPrices.bat": check right now.
- "Turn off auto-update.bat" / "Turn on auto-update.bat": stop or restart the automatic checks.
It only downloads from github.com/jumjumgaming-cloud/ForeverPrices-addon and only changes this
folder. Your prices and history are kept: they're saved in WTF\Account\...\SavedVariables.
/fp updates off: no "new update" chat message.

Drop chances (Drops.lua) come from the CMaNGOS Classic database (GPLv3):
https://github.com/cmangos/classic-db
