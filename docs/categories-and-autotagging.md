# Categories & auto-tagging

Categories are user-defined with a name, colour, and SF Symbol, and support one
level of sub-categories (e.g. *Groceries › Supermarket*). A starter set is
seeded on first launch. Kinds are *spending*, *income*, or *transfer*.

**Learning auto-tagging**: when you categorize a transaction, Tally records the
merchant → category association (a merchant is inferred from the description,
typically the parenthetical part). Future transactions from the same merchant
are pre-**suggested** with a wand/`?` marker while pending. Accept with **⌘J**,
pick another category, or just **confirm** — confirming applies the suggestion.

The longest, most specific matching merchant pattern wins.

## Automatic categorization

After an import, Tally proposes a category for every new transaction — nothing is
applied until you approve it (see *[Reviewing proposals](transactions-and-review.md)*).
Proposals come from two sources, deterministic first:

1. **Known merchants** are matched instantly from the learned merchant memory
   above — no model involved.
2. **Unknown merchants** are sent to an **on-device language model** (Apple's
   Foundation Models, built into macOS 26+). It picks the best fit from *your*
   existing categories, guided by a few examples drawn from your own confirmed
   history, so suggestions reflect your taxonomy and habits. It only classifies
   each distinct merchant once and fans the result out to that merchant's rows.

Everything runs **locally** — no transaction data leaves your Mac. If the model
is unavailable (Apple Intelligence turned off, still downloading, or an older
macOS), Tally quietly falls back to merchant-memory matching and tells you how to
enable the model.

### Proposing new categories

When nothing existing fits, the model can **propose a new category** rather than
force a bad match. To keep your taxonomy from sprawling, proposals that are near
a category you already have are snapped to the existing one, and repeat proposals
for the same new category are merged into a single suggestion. A proposed new
category is **never created without your explicit approval**; review and create
them from the **Proposed Categories** sheet (see below).

### Learning loop

Accepting or overriding a proposal records the merchant → category association,
exactly like manual categorization. So each import teaches Tally more, resolves
more merchants deterministically next time, and relies on the model less.
