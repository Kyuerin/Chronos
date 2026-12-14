# AIO Utility Hub — project notes

Roblox Lua (Luau) hub script `AIO_UtilityHub.lua` + companion `PartInspector.lua`. Owner prefers short answers.

## Executor: Solara
- NO hookmetamethod / hookfunction / decompile. `require` returns a separate module copy (spying on modules doesn't work).
- Works: writefile, makefolder, setclipboard, fireproximityprompt, VirtualInputManager (mouse/key events).
- So automation = read the game's GUI on screen + simulate clicks/keys. Screen pos = AbsolutePosition + GuiService:GetGuiInset() (inset 58).

## Hard rules
- Main chunk is AT the 200-local-variable limit. Never add new top-level `local`s — put new state in existing tables: `farmExtras.STP`, `farmExtras.SAME`, `farmExtras.FC`, `FC.Q`, `tabs.NPC`.
- Syntax check: load the whole file with Lua 5.1 `loadstring` (no lua.exe here: use Python `py` + the `lupa` package's `lua51`). The only expected error is the Luau `continue` line (`if os.clock() - lastPrompt < 1 then continue end`).
- Sections are top-level `do ... end -- section` blocks: a `local` inside one (e.g. `farmCropBox`, `updateFarmButtons` in the farm block 2553–5001) is NOT visible from another — it reads as a nil global at runtime and the syntax check won't catch it. Share through tables (`farmExtras.cropBox`, `farmExtras.updateButtons`).
- Features share the character via `Scheduler.acquire(name, timeout)` / `release` / `Scheduler.priority` (Shards take priority).

## Inspector workflow (how to get game data)
- In game, press **Numpad 0** (or PageDown) to save a GUI snapshot `GuiSnap_*.txt` (path/class/pos/size/text of all GUI + world labels) into the Solara workspace folder.
- "Auto" capture snapshots fishing/cooking/quest stages automatically. "Meta" dumps ReplicatedStorage.Modules.Metadata into `GameMeta/`.

## Trace (what went wrong)
- Hub's Quests page "Trace: ON" (default on) writes `TempusAeternum/Trace/trace_<session>.txt` (keeps last 10, rolls at 2 MB). Lines: LOG (hub log), PROMPT, CLICK (+GUI under mouse), KEY, EQUIP, SAY/CHOICES (dialogue), POPUP (game notifications), STATE/QUESTS (snapshot when changed, every 30s anyway). Read the newest trace first when the user reports a problem.
- World scan (same toggle): `TempusAeternum/Scan/new_<session>.txt` = only things never seen before (PROMPT, MODEL, WORLDTEXT, TAG, PLAYERATTR/LIGHTATTR/WORLDATTR, DATA, REMOTEEVENT/MODULESCRIPT, GUI, TOOL); `Scan/known.txt` = everything seen. Runs 15s after load, on cave enter/leave, every 5 min. Read it before asking the user for snapshots.

## Game facts
- Remotes: `Modules.Utility.RemoteManager.Fire("GardenPlant", seed, {{pen,cell}})`, `Fire("ProduceAction","Collect",pen,dropId)`.
- Fishing: `PlayerGui.MainGui.FishingGui.Hook`, `.Reel.Track.Zone` / `.Fish`, `.Reel.Catch.Fill`.
- Cooking: `MainGui.CookGui.Page.Left.List.Entry_N`, `Page.Right.CookSlot.Cook`; stages in `MainGui.WorkGui.Step` text; stir needle `WorkGui.Pace.Needle` vs `Pace.Track.Good`; ingredient keys at `Workspace.World.Visuals.WorkFx.WorkCopy.Part.CookingItemKey.TextLabel`; stove prompt "Florencia's Stove"/"Cook".
- NPCs: `Workspace.World.NPCs.<Name>.HumanoidRootPart.TalkAttachment` prompt (ActionText "Talk"). Dialogue: `PlayerGui.Dialogue.Column.Header.NpcName`, `Column.Line`, `Column.Next`; choices are labels like `#1 ["..."]` (number-key fallback if the click misses).
- Quest panel: `MainGui.QuestGui.Panel.Window.List` → "Section" (Bar.Title "Side Quests" / "Bond Quests" = friendship) and "Quest" (Body.Content.Top.Tag.Giver, Top.Title, Top.Sum "a/b", Tasks.TaskN.Bar.What/Count). Finished quest: Top.Sum = "Done!", task Count = "Complete!" or "Return to <NPC>!".
- Quest Board: `MainGui.QuestBoardGui.Page` → `Board.Notes.NoteN.{Hit (button), Paper.Poster/Title/Reward/Chip.Label (Easy/Normal/Hard)}`, `Footer.TakeSlot.Take`, `Header.Close`. One request at a time; turn in to the poster ("Here you go!" / "All done!"). How the board opens (world prompt?) unconfirmed.
- Map travel: `player:SetAttribute("OpenPanel","Map")` opens `MainGui.MapGui.Page`; click `Panel.Pins.<Place>.Button` (Farm, Sell, Seeds, Eggs, Fishing, Smithy, Cave, QuestBoard, Cooking, Enchanting; in cave CaveExit/Elevator/Cauldron; Deepslate LiftDown/DeepExit). `player:GetAttribute("Travelling")` while gliding; `Lighting:GetAttribute("InCave")`.
- Monsters: CollectionService tag "Monster", attrs Monster (name), Health, MaxHealth, Dead. Land animals: Boar, Giant Boar, Wild Fowl — they do NOT count for "Defeat N monsters" (only cave monsters do). Deepslate (Layer2): Deep Lurker, Deepslate Skeleton, Great Slate Mole, Lichen Bat, Slate Crawler, Slate Monarch, Slatling. Others in cave layer 1. Juan's quests (Cave1–15) are Defeat tasks.
- Trees: CollectionService tag "ChoppableTree" (attrs TreeKind, HP, Hits; cave ones have CaveKind, e.g. Azalea, Dripleaf, GlowMushroom in Map.Cave.Decor). Garden fruit trees carry the tag too (Crop attr, under Visuals.GardenView): never chop those. Chop/Bring-a-tree-item tasks: `Q.doChop(q, t, kind, cave)`.
- Pets: bag Tool with attrs Pet=true, PetId, Mutation ("Blessed" or none); tool Name = species. Place = hold it + `Fire("PlacePet", penIndex, x, z)` (x/z local to the pen Floor CFrame, within Area); back to bag = `Fire("PickUpPet", penIndex, petId)`. Pen entries (FieldData.Decode(Data.FieldPets)[penIndex]) have Kind="Pet", Id, Name (species), Mutation, X, Z. PenCapacity 10. ProduceConfig.Items: {Name, From=species, Mutation, Every} (Scute←Turtle, Wool←Sheep, Milk←Cow, Duck Egg←Duck; Blessed → Golden ...). Decompiled client scripts: `FarmDump/`, old exports: `Garden Game/`, metadata dumps: `GameMeta/`.
- Gifting (Friends panel): NPC model attr `Dialogue` = BondConfig.Friends key (Chef=Florencia, Seller=Eino...). Last meal/present times in `Data.Bonds` (BondConfig.Decode → .Meal[key] / .Present[key]); ready after MealEvery / PresentEvery (21600s). Give = hold a Food tool + dialogue option "Here, have some food!" (Present: "Here, this is for you!", non-food). CookingConfig.Recipes {Name, Rarity, Needs {Kind, Name, Count}, GoldenDish}; GoldenDishes carry their own Rarity (up to Mythic). Hub: `Q.giveMeals` (runs when Bond: ON).
- Quest task types (QuestConfig.Types): Defeat, Catch, Cook, Harvest, Plant, Mine, Break, Chop, Sell, Have/Bring, Hatch, Feed, Collect, Craft, Repair...
- NPC quest mark: `NPCs.<Model>.HumanoidRootPart.Overhead` (or `OverheadLink.Value`) `.QuestMark` → the visible child is the state: `Offer` (!), `Active` (grey ?, quest in progress), `Done` (hand in).
- Dialogue choice element: `AnswerN` Frame → `Button` (TextButton) + `Text` (label `#N ["..."]`); quest choices have a `Quest` icon, bond ones a `Bond` frame.
- Dialogue answers: side quest "Any jobs for me?"; friendship quest "How are you?" → "Can I help you with anything?" → "You can count on me." / "So you DO need help."; turn-in "Here's what you asked for!". Avoid "Here, have some food!", picnic, "What do you like?".

## Hub sections
Ctrl wheel; section X = NPC (Quests + Fish & Cook). Auto Farm: Stand (Walk/Middle/Teleport + I–V speed), Same-seed replant, pet drops via remote every 5s. Zone Hunter: pickaxe mining, yields to Monarch Shards.

## Unconfirmed
- Reel hold direction (auto-learned in `FC.dir`).
