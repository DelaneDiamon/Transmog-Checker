# Changelog

## 1.1.5 (2026-12-04)

- New: Ctrl-click a look on the Appearances tab to try it on in the dressing room.
- New: the item list of a look and the Buy window show each item's icon, and its tooltip when you point at it.

## 1.1.4 (2026-12-02)

- New: Shift-click an item in a look's item list on the Appearances tab to link it in chat; Ctrl-click previews it in the dressing room.
- New: jump to an item's look on the Appearances tab: Shift-click its link while the tab is open, or type /tc look with the link. Filters that hide the look are loosened, and its tile is highlighted.
- Fixed: when a search finds looks that the Show, class, type or source filters hide, the Appearances tab says so instead of saying nothing matches.
- Fixed: looks the game's Collections list leaves out no longer show a tiny, zoomed-out model on the Appearances tab.

## 1.1.3 (2026-12-02)

- Fixed: a look's tooltip on the Appearances tab names the cheapest item for sale, instead of another item with the same look that may not be sold at all.
- Fixed: tooltips and the Source filter now count every item with a look, including items the game's Collections leaves out (such as some world drops), each once and only once the game knows its name.

## 1.1.2 (2026-12-02)

- Fixed: the Appearances tab now shows every look the scan finds for sale, including looks the game's Collections list leaves out (such as many low-level world drops).

## 1.1.1 (2026-11-28)

- Also published on Wago Addons.

## 1.1.0 (2026-11-27)

- New: TransmogChecker is available in German, French, Italian, Spanish (EU and Latin America), Portuguese (Brazil), Russian, Korean, Simplified Chinese and Traditional Chinese.
- New: it follows the game's language. The Language setting on the settings page overrides it, for the game's own words it shows too (such as "Collected" and the source names); a change applies after the interface reloads. The setting shows a flag beside each language and is labelled "Language" in every language.
- New: an armor type dropdown on the armor slots of the Appearances tab narrows the looks and their item list to Cloth, Leather, Mail or Plate, among the types the chosen class can wear; it is kept between sessions.
- Changed: the Buy button in the item list fits longer words.
- Changed: the tooltip preview on the settings page shows one other item with the same look instead of three, so it stays short in every language.
- The translations are new, and corrections are welcome.

## 1.0.0 (2026-11-27)

- New: an Appearances tab on the auction house window. It shows every appearance of a slot as tiles and which of them are for sale, with the lowest price on each tile.
- New: Scan slot reads the auction house for the chosen slot; by default it runs when the tab opens.
- New: click a tile to check the auction house for that appearance, click it again to see the items for sale, and buy one at its buyout from a small dialog.
- New: filters and a sort on the tab: Show (All, Collected, Not collected), For sale only, Source, Class, weapon type, Search, and Sort (Collections order, Price: low to high, Price: high to low). The tab starts on Not collected, sorted by price, low to high.
- New: a settings page in Options > AddOns, with a preview of the tooltip. `/tc` and the minimap's addon list open it.
- New: two tooltip styles, Full and Compact, a choice of color for "Not collected", and a choice of when to list the other items with the same look.
- New: tooltips show the lowest auction price the Appearances tab has seen this session, and say how to collect a look from an item you bought or have in your bags.
- Changed: the game's own "not collected" line is now always hidden while TransmogChecker's lines show; `/tc blizz` no longer turns this off.
- Changed: `/tc` opens the settings page instead of printing the settings. `/tc help` lists the commands.
- Your earlier "hide alternatives when collected" choice carries over as Other items with this look.
