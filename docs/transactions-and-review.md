# Transactions & review

**Transactions** is the unified browser for everything you've imported. Pick
**All Transactions** or a specific account in the sidebar; filter by status with
the **All / To Review / Confirmed** control. Columns (Date, Account,
Description, Amount, Category, Work, Status) are click-to-sort.

Review happens right here — select one or more rows and act via the toolbar,
the **Transaction** menu, or keyboard shortcuts:

- **⌘K** — assign a category (searchable palette)
- **⌘J** — accept the suggested category
- **⌘W** — toggle "work expense"
- **⌘↩** — confirm · **⌘⌫** — reject

Pending rows needing review are counted as **badges** on the sidebar (toggle in
Settings). Confirming a row with an accepted suggestion applies that category,
so a reviewed row shows a verified category rather than a suggestion.

## Reviewing proposals

After an import, Tally stages a category **proposal** on each new transaction
(see *[Automatic categorization](categories-and-autotagging.md)*). Proposals are
shown in the Category column with a ✨ marker (e.g. *Restaurants?*) and are not
applied until you approve them. The **Categorize** toolbar menu drives the bulk
flow:

- **Suggest Categories** — (re)run classification on the uncategorized rows that
  are shown or selected. Useful to catch up historical rows, or to try again
  after enabling the on-device model.
- **Accept Suggested** — apply the staged proposals for the shown or selected
  rows in one go. You can still override any single row inline in the Category
  column; accepting a category does **not** confirm the transaction.

### Proposed new categories

When the model suggests a category you don't have yet, a **Proposed Categories**
button appears in the toolbar (badged with the count). It opens a sheet listing
each suggestion with its proposed **name**, where it would **sit** (top-level or
nested under an existing category), the **example transactions** that triggered
it, and how **many** rows would use it. For each one you can:

- **Create** — add the category and apply it to its transactions.
- **Create & Edit** — rename or re-parent it first, then create.
- **Reject** — discard it; its transactions return to needing review.

## Status bar

Enable **Show status bar** in Settings for a Finder-style bar along the bottom
of the ledger. It summarizes, right-aligned, what you're looking at:

- The transaction count — **N transactions** when everything is visible, or
  **Showing X of Y transactions** when a status filter or search is narrowing
  the list.
- When you select **two or more** rows, the selected count and their **sum** —
  e.g. **2 transactions selected. Sum: CHF 0.00**. The sum only appears when the
  selected rows share one currency; with mixed currencies it shows just the count.

## Search

Press **⌘F** (or click the search field in the top-right of the toolbar, which
expands on demand) to search the ledger. Search narrows the list live and works
alongside the status filter and account scope.

It matches broadly across each transaction's **description**, original bank
text, **merchant**, **category**, **account**, **tags**, **note**, **amount**,
and **currency**. Type multiple words to require all of them — so `netflix 12`
finds Netflix rows near CHF 12, and `CHF 64` finds a 64.00 charge on a CHF
account. Clearing the field restores the full list.
