# Red Flag Sync

Adds **guild lists** to [Red Flag](https://www.curseforge.com/wow/addons/red-flag) and shares them
with your guild members. For World of Warcraft **TBC Anniversary**.

Red Flag on its own is a personal blacklist. Red Flag Sync adds a second list per guild that every
guild member running Red Flag Sync sees and can add to – with the same private warnings, tooltips
and personal notes as your personal list.

## Requirements
- [Red Flag](https://www.curseforge.com/wow/addons/red-flag) (CurseForge)
- [Ace3](https://www.curseforge.com/wow/addons/ace3)

## Installation
**WowUp:** *Get Addons* → *Install from URL* → paste `https://github.com/Consita/Red-Flag-Sync`

**Manually:** download `RedFlagSync-x.y-bc.zip` from the latest
[release](https://github.com/Consita/Red-Flag-Sync/releases) and extract it into
`World of Warcraft\_anniversary_\Interface\AddOns\` (you should end up with an `AddOns\RedFlagSync` folder).

Restart the game completely after installing.

## What you get
- **Guild tabs** in the Red Flag window (`/rf`): *Players* and *Guilds* of your guild's list, next to
  *My Players* and *My Guilds* (your personal list).
- **Share with Guild** copies a personal entry to the guild list, **Add to Personal** does the reverse.
- **Community notes** on guild-list entries, shared with your guild. Your personal notes stay private.
- **One list per guild** – alts in other guilds have their own list and never see or send yours.

## Sync & privacy
- Syncs **only with members of your own guild** who run Red Flag Sync, in the background –
  nothing is ever posted in chat and flagged players are never contacted.
- **The Guild Master sets one rule for the whole guild** in `/rfs`:
  - *Who sees the list* – which ranks receive the guild list and community notes
  - *Who can add & edit* – whose new entries and note changes count
  - *Who can remove* – whose removals count

  Everyone else can read the list but not change it.

  e.g. *All ranks* / *Member & above* / *Officer & above*: everyone gets warned, members can add,
  only officers can remove.
  The rule is the same for every member, so everyone keeps the same list. Without a rule, every member
  can see and change the list.
- **Officers pass the rule on**, so it reaches everyone even while the Guild Master is offline. Officers
  are all ranks whose name contains "Officer" (e.g. *Officer* and *Officer Alt*); only the Guild Master
  can set or change the rule.
- **Removals stick**: a removed player only comes back if someone adds them again. You get a private
  chat line saying who removed whom.
- All members need Red Flag Sync 1.2.0 or newer to sync with each other.
- Changes sync instantly; on login you catch up on everything you missed.
- Your **personal list and personal notes are never sent**.
- Guild lists are **kept** when you leave a guild. A character only sees the list of the guild it is in;
  rejoin the guild and its list is back.

## Commands
| Command | |
|---|---|
| `/rfs` | Open the Red Flag Sync settings |
| `/rfs sync` | Request a sync from online guild members |
| `/rfs list` | Open the guild list |
| `/rfs status` | Show sync status (guild, roster, last sync) |
| `/rfs debug` | Explain in chat what is sent and why messages are dropped (until /reload) |

## Compatibility
Red Flag Sync only uses Red Flag's stable add-on interface (`RedFlagAPI` version 1), so it keeps
working when Red Flag is updated.
