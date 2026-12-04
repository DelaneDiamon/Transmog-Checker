-- Browser harness: runs the appearance browser's files against a fake client
-- and asserts what they do through their public interface.
-- Usage, from the repo root: lua5.1 dev/browser-harness/run.lua
-- Exits 1 when any test fails.
local here = (arg[0]:match("^(.*)[/\\]") or ".")
local repo = arg[1] or (here .. "/../..")
local Fake = dofile(here .. "/fake_client.lua")
local realPrint = print

local tests, failures = {}, 0
local function test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end
local function check(cond, what)
    if not cond then error("expected " .. what, 2) end
end
local function equal(actual, expected, what)
    if actual ~= expected then
        error(("%s: expected %s, got %s"):format(what, tostring(expected), tostring(actual)), 2)
    end
end
local function sameState(before, after, what)
    for k, v in pairs(before) do
        if after[k] ~= v then
            error(("%s: Collections' %s was %s, is %s"):format(what, k, tostring(v), tostring(after[k])), 2)
        end
    end
end

-- The saved browser choices (TransmogCheckerDB.browser) the tests written
-- before slice B run with: Show on Not collected, Scan when shown off and,
-- since slice C, the sort Collections order: the start and the reads of the
-- catalogue they were written for. New tests
-- give opts.saved: their own saved table, or false for none at all.
local function oldStart() return { show = "Not collected", scanWhenShown = false, sort = "default" } end

-- A fresh client with every file of the .toc loaded and the saved table in
-- place, handed to the state as ADDON_LOADED would hand it over.
local function boot(opts)
    local c = Fake.new(opts)
    c.loaded = c.loadToc(repo)
    local saved = opts and opts.saved
    if saved == nil then saved = oldStart() end
    if saved then
        TransmogCheckerDB = { browser = saved }
        TC.BrowserState.Bind(saved)
    end
    return c
end
local function ids(list)
    local out = {}
    for i, a in ipairs(list) do out[i] = a.id end
    return table.concat(out, ",")
end

---------------------------------------------------------------- Query queue

-- A name browse through the queue; the record counts its answers.
local function queueBrowse(text, maxPages)
    local r = { done = 0, failed = 0 }
    TC.AuctionQueue.Browse({ searchString = text, sorts = {}, filters = {} }, maxPages or 5, {
        done = function(rows, cut) r.done, r.rows, r.cut = r.done + 1, rows, cut end,
        failed = function(reason) r.failed, r.reason = r.failed + 1, reason end,
    })
    return r
end
local function listing(name, itemID, minPrice, extra)
    local l = { name = name, itemID = itemID, minPrice = minPrice, totalQuantity = 1 }
    for k, v in pairs(extra or {}) do l[k] = v end
    return l
end
local function answeredOnce(r, what)
    equal(r.done + r.failed, 1, what .. ": answers")
end

test("queue: one message in flight; the next goes out only once the first is answered and the client is ready", function()
    local c = boot()
    c.ah.listings = { listing("Willow Boots", 1, 100), listing("Linen Boots", 2, 200) }
    local a, b = queueBrowse("Willow"), queueBrowse("Linen")
    equal(#c.ah.sends, 1, "sends at once")
    c.advance(0.26)
    equal(a.done, 1, "first answered")
    equal(#a.rows, 1, "first rows")
    equal(#c.ah.sends, 1, "sends after the answer, throttle still closed")
    c.advance(0.05)
    equal(#c.ah.sends, 2, "sends once the client is ready")
    c.advance(0.3)
    equal(b.done, 1, "second answered")
    equal(b.rows[1].itemKey.itemID, 2, "second rows")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("queue: nothing is sent while the client is not ready; the ready event sends it", function()
    local c = boot()
    c.ah.ready = false
    local r = queueBrowse("Boots")
    c.advance(1)
    equal(#c.ah.sends, 0, "sends while not ready")
    c.ah.ready = true
    c.fire("AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
    equal(#c.ah.sends, 1, "sends after the ready event")
    c.advance(0.3)
    equal(r.done, 1, "answered")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("queue: polling sees the client ready when no event comes", function()
    local c = boot()
    c.ah.ready, c.ah.readyEvent = false, false
    local a, b = queueBrowse("Boots"), queueBrowse("Shoes")
    c.advance(1)
    c.ah.ready = true
    c.advance(0.3)
    equal(#c.ah.sends, 1, "first sent by polling")
    c.advance(1)
    equal(a.done, 1, "first answered")
    equal(#c.ah.sends, 2, "second sent by polling, without the ready event")
    c.advance(1)
    equal(b.done, 1, "second answered")
end)

test("queue: later pages are read until the client has the full result or maxPages is reached", function()
    local c = boot()
    c.ah.pageSize = 2
    for i = 1, 5 do c.ah.listings[i] = listing("Boots " .. i, i, i * 10) end
    local r = queueBrowse("Boots", 5)
    c.advance(5)
    equal(r.done, 1, "answered")
    equal(#r.rows, 5, "rows of all three pages")
    equal(#c.ah.more, 2, "requests for more")
    c = boot()
    c.ah.pageSize = 2
    for i = 1, 5 do c.ah.listings[i] = listing("Boots " .. i, i, i * 10) end
    r = queueBrowse("Boots", 2)
    c.advance(5)
    equal(#r.rows, 4, "rows of two pages")
    equal(#c.ah.more, 1, "requests for more with maxPages 2")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("queue: each failure answers once with its reason and fails what is queued behind it", function()
    local cases = {
        { set = function(ah) ah.fail = true end, at = 0.3, reason = "browse failure" },
        { set = function(ah) ah.silent = true end, at = 5.3, reason = "no answer" },
        { set = function(ah) ah.ready, ah.neverReady = false, true end, at = 5.3, reason = "not ready" },
    }
    for _, case in ipairs(cases) do
        local c = boot()
        case.set(c.ah)
        local a, b = queueBrowse("Boots"), queueBrowse("Shoes")
        c.advance(case.at - 0.6)
        equal(a.failed + b.failed, 0, case.reason .. ": failures before the limit")
        c.advance(0.6)
        answeredOnce(a, case.reason .. ", first")
        answeredOnce(b, case.reason .. ", queued")
        equal(a.failed, 1, case.reason .. ": first failed")
        equal(b.failed, 1, case.reason .. ": queued failed")
        check(tostring(a.reason):find(case.reason, 1, true), case.reason .. " in the reason, got " .. tostring(a.reason))
        check(#c.ah.sends <= 1, case.reason .. ": the queued browse not sent")
        c.advance(20)
        answeredOnce(a, case.reason .. ", first, later")
        answeredOnce(b, case.reason .. ", queued, later")
    end
end)

test("queue: after CancelAll no handler is called, late events change nothing, and the queue works again", function()
    local c = boot()
    c.ah.listings = { listing("Willow Boots", 1, 100) }
    local a, b = queueBrowse("Willow"), queueBrowse("Willow")
    TC.AuctionQueue.CancelAll()
    c.advance(10)
    c.fire("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
    c.fire("AUCTION_HOUSE_BROWSE_FAILURE")
    equal(a.done + a.failed + b.done + b.failed, 0, "handler calls after CancelAll")
    equal(#c.ah.sends, 1, "sends: only the one in flight before CancelAll")
    local r = queueBrowse("Willow")
    c.advance(1)
    equal(r.done, 1, "a browse after CancelAll")
    equal(c.pendingTimers(), 0, "timers left running")
end)

test("queue: browse events with nothing in flight are ignored", function()
    local c = boot()
    c.fire("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
    c.fire("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", {})
    c.fire("AUCTION_HOUSE_BROWSE_FAILURE")
    c.fire("AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
    equal(#c.ah.sends, 0, "sends")
    -- an answer that comes while the next browse still waits for the client
    c.ah.ready = false
    local r = queueBrowse("Boots")
    c.fire("AUCTION_HOUSE_BROWSE_FAILURE")
    c.fire("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
    equal(r.done + r.failed, 0, "answers before the send")
    c.ah.ready = true
    c.advance(1)
    equal(r.done, 1, "answered after its own send")
end)

test("queue: a missing auction call answers as a failure, with no error and no send", function()
    for _, opts in ipairs({ { noAuctionHouse = true }, { noAuction = { "SendBrowseQuery" } },
        { noAuction = { "IsThrottledMessageSystemReady" } }, { noAuction = { "RequestMoreBrowseResults" } },
        { noTimer = true } }) do
        local c = boot(opts)
        local ok, r = pcall(queueBrowse, "Boots")
        check(ok, "no error: " .. tostring(r))
        if not opts.noAuctionHouse then c.advance(10) end
        answeredOnce(r, "missing call")
        equal(r.failed, 1, "failed")
        equal(#c.ah.sends, 0, "sends")
    end
end)

test("queue: a browse stopped at maxPages says it was cut off; one with the full result does not", function()
    local c = boot()
    c.ah.pageSize = 2
    for i = 1, 5 do c.ah.listings[i] = listing("Boots " .. i, i, i * 10) end
    local cut, full = queueBrowse("Boots", 2), queueBrowse("Boots", 3)
    c.advance(10)
    equal(#cut.rows, 4, "rows of two pages")
    equal(cut.cut, true, "cut off at maxPages")
    equal(#full.rows, 5, "rows of all three pages")
    check(not full.cut, "the full result not cut off")
end)

local function rawBrowse(text, handlers)
    TC.AuctionQueue.Browse({ searchString = text, sorts = {}, filters = {} }, 5, handlers)
end

test("queue: a handler that raises is reported once and the browses behind it are still sent and answered", function()
    local c = boot()
    c.ah.listings = { listing("A", 1, 1), listing("B", 2, 2) }
    rawBrowse("A", { done = function() error("done boom") end, failed = function() end })
    local b = queueBrowse("B")
    local ok, err = pcall(c.advance, 5)
    check(ok, "no error out of the client's event: " .. tostring(err))
    equal(#c.ah.sends, 2, "sends")
    equal(b.done, 1, "the browse behind answered")
    equal(#c.errors, 1, "errors reported")
    check(c.errors[1]:find("done boom", 1, true), "the error reported, got " .. tostring(c.errors[1]))
    -- a failed handler that raises: what is queued behind still fails once
    c = boot()
    c.ah.silent = true
    rawBrowse("A", { done = function() end, failed = function() error("failed boom") end })
    b = queueBrowse("B")
    ok, err = pcall(c.advance, 10)
    check(ok, "no error from a raising failed handler: " .. tostring(err))
    equal(b.failed, 1, "the browse behind failed once")
    equal(#c.errors, 1, "errors reported for the failed handler")
    -- without the client's error handler nothing breaks either
    c = boot()
    c.ah.listings = { listing("A", 1, 1), listing("B", 2, 2) }
    geterrorhandler = nil
    rawBrowse("A", { done = function() error("unreported") end, failed = function() end })
    b = queueBrowse("B")
    ok, err = pcall(c.advance, 5)
    check(ok, "no error without geterrorhandler: " .. tostring(err))
    equal(b.done, 1, "the browse behind answered without geterrorhandler")
end)

local function ownSends(c)
    local n = 0
    for _, s in ipairs(c.ah.sends) do if not s.foreign then n = n + 1 end end
    return n
end

test("queue: a browse another addon sends while ours is in flight fails ours and what is queued behind", function()
    local c = boot()
    c.ah.listings = { listing("Willow Boots", 1, 100), listing("Linen Boots", 2, 200) }
    local a, b = queueBrowse("Willow"), queueBrowse("Linen")
    c.advance(0.1)
    c.foreignBrowse({ searchString = "Linen", sorts = {}, filters = {} })
    equal(a.failed, 1, "ours failed")
    check(tostring(a.reason):find("another browse", 1, true), "the reason, got " .. tostring(a.reason))
    equal(b.failed, 1, "the queued browse failed")
    c.advance(5)
    answeredOnce(a, "ours after both result events")
    answeredOnce(b, "queued after both result events")
    equal(ownSends(c), 1, "our sends: no retry, the queued one not sent")
    -- nothing of ours in flight: a foreign browse changes nothing
    c.foreignBrowse()
    local r = queueBrowse("Willow")
    c.advance(0.1)
    c.advance(2)
    equal(r.done, 1, "a browse after the foreign one")
    equal(r.rows[1].itemKey.itemID, 1, "its own rows")
    -- a foreign browse while ours still waits for the client: no reaction
    c = boot()
    c.ah.ready = false
    r = queueBrowse("Willow")
    c.foreignBrowse()
    equal(r.failed, 0, "not failed before our send")
    -- the foreign answer comes at 0.25 s, the client is ready at 0.3 s
    c.advance(2)
    equal(r.done, 1, "answered after its own send")
end)

---------------------------------------------------------------- Query queue: Search (step 7)

local KEY = { itemID = 501, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 }
local function auction(id, buyout, extra)
    local r = { auctionID = id, buyoutAmount = buyout, quantity = 1, timeLeft = 1, owners = {}, totalNumberOfOwners = 1,
        containsOwnerItem = false, containsAccountItem = false, containsSocketedItem = false }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end
local function queueSearch(key)
    local r = { done = 0, failed = 0 }
    TC.AuctionQueue.Search(key or KEY, {
        done = function(rows) r.done, r.rows = r.done + 1, rows end,
        failed = function(reason) r.failed, r.reason = r.failed + 1, reason end,
    })
    return r
end

test("queue Search: nothing is sent until the key info is there; it is sent when the info arrives by event", function()
    local c = boot()
    c.ah.searchListings["501:0"] = { auction(7, 500) }
    -- the event comes at 12 ms; the poll would only come at 250 ms
    local r = queueSearch()
    equal(#c.ah.searches, 0, "searches before the key info")
    c.advance(0.013)
    equal(#c.ah.searches, 1, "searches once the event came")
    equal(c.ah.searches[1].dropped, nil, "the search was not dropped")
    equal(c.ah.searches[1].sorts[1].sortOrder, 4, "sorted by buyout")
    equal(c.ah.searches[1].sorts[1].reverseSort, false, "cheapest first")
    equal(c.ah.searches[1].separate, false, "separateOwnerItems false, as the probe sent it")
    c.advance(0.3)
    equal(r.done, 1, "answered")
    equal(r.rows[1].auctionID, 7, "the result rows")
    equal(r.rows[1].buyoutAmount, 500, "the result's buyout")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("queue Search: the key info seen only by polling sends it", function()
    local c = boot()
    c.ah.keyEvent = false
    local r = queueSearch()
    c.advance(0.2)
    equal(#c.ah.searches, 0, "searches before the poll")
    c.advance(0.1)
    equal(#c.ah.searches, 1, "sent at the poll")
    c.advance(0.3)
    equal(r.done, 1, "answered")
end)

test("queue Search: a send the client dropped (ready still true right after) is sent again", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    c.ah.dropSearches = 1
    c.ah.searchListings["501:0"] = { auction(7, 500) }
    local r = queueSearch()
    equal(#c.ah.searches, 1, "the first send at once")
    equal(c.ah.searches[1].dropped, true, "the first send dropped")
    c.advance(0.26)
    equal(#c.ah.searches, 2, "sent again at the next poll")
    c.advance(0.3)
    equal(r.done, 1, "answered")
    equal(#c.ah.searches, 2, "no further send")
end)

test("queue Search: the repeated result event finishes the search once and changes nothing after", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    c.ah.searchListings["501:0"] = { auction(7, 500) }
    c.ah.listings = { listing("Willow Boots", 501, 100) }
    local r = queueSearch()
    local b = queueBrowse("Willow")
    c.advance(0.26)
    equal(r.done, 1, "search answered")
    equal(#c.ah.sends, 0, "the browse waits for the client")
    -- the repeat comes at 0.55 s, while the browse is in flight
    c.advance(0.6)
    equal(r.done + r.failed, 1, "the search answered once")
    equal(b.done, 1, "the browse answered, not disturbed by the repeat")
    c.fire("ITEM_SEARCH_RESULTS_UPDATED", KEY)
    equal(r.done + r.failed, 1, "a late event changes nothing")
end)

test("queue Search: an answer for another item key does not finish ours", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    c.ah.silent = true
    local r = queueSearch()
    c.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 501, itemLevel = 0, itemSuffix = 9, battlePetSpeciesID = 0 })
    c.fire("ITEM_SEARCH_RESULTS_UPDATED", { itemID = 502, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 })
    equal(r.done + r.failed, 0, "answers")
end)

test("queue Search: each failure answers once with its reason", function()
    local cases = {
        { set = function(ah) ah.keyNever["501:0"] = true end, at = 5.3, reason = "no item key info" },
        { set = function(ah) ah.keyKnown["501:0"] = true; ah.silent = true end, at = 5.3, reason = "no answer" },
        { set = function(ah) ah.keyKnown["501:0"] = true; ah.ready, ah.neverReady = false, true end, at = 5.3,
            reason = "not ready" },
        -- three sends, at 0, 0.25 and 0.5 s (fix F5)
        { set = function(ah) ah.keyKnown["501:0"] = true; ah.dropSearches = 1000 end, at = 0.75, reason = "dropped" },
    }
    for _, case in ipairs(cases) do
        local c = boot()
        case.set(c.ah)
        local r = queueSearch()
        c.advance(case.at - 0.6)
        equal(r.failed, 0, case.reason .. ": failures before the limit")
        c.advance(0.6)
        answeredOnce(r, case.reason)
        equal(r.failed, 1, case.reason .. ": failed")
        check(tostring(r.reason):find(case.reason, 1, true), case.reason .. " in the reason, got " .. tostring(r.reason))
        local sent = #c.ah.searches
        c.advance(20)
        answeredOnce(r, case.reason .. ", later")
        equal(#c.ah.searches, sent, case.reason .. ": sends after the failure")
        equal(c.pendingTimers(), 0, case.reason .. ": timers left running")
    end
end)

test("queue Search: a search and a browse are never in flight together, in either order", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    local b = queueBrowse("Willow")
    local r = queueSearch()
    equal(#c.ah.sends, 1, "the browse sent")
    equal(#c.ah.searches, 0, "the search waits behind the browse")
    c.advance(0.26)
    equal(#c.ah.searches, 0, "the search waits for the client")
    -- the client is ready at 0.3 s; the search answers at 0.55 s
    c.advance(0.05)
    equal(#c.ah.searches, 1, "the search sent once the browse was answered and the client ready")
    local b2 = queueBrowse("Linen")
    c.advance(0.2)
    equal(#c.ah.sends, 1, "the next browse waits behind the search")
    equal(r.done, 0, "the search not answered yet")
    c.advance(2)
    equal(b.done + r.done + b2.done, 3, "all answered")
    equal(#c.ah.sends, 2, "two browses")
end)

test("queue Search: CancelAll stops a search before and after its send", function()
    local c = boot()
    local r = queueSearch()
    TC.AuctionQueue.CancelAll()
    c.advance(10)
    equal(#c.ah.searches, 0, "no send after CancelAll")
    equal(r.done + r.failed, 0, "no answer after CancelAll")
    c = boot()
    c.ah.keyKnown["501:0"] = true
    r = queueSearch()
    equal(#c.ah.searches, 1, "sent")
    TC.AuctionQueue.CancelAll()
    c.advance(10)
    equal(r.done + r.failed, 0, "no answer after CancelAll")
    equal(TC.AuctionQueue.IsIdle(), true, "idle")
    equal(c.pendingTimers(), 0, "timers left running")
end)

test("queue Search: a foreign browse does not fail a search; a missing search call fails with no error", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    local r = queueSearch()
    c.foreignBrowse()
    c.advance(1)
    equal(r.done, 1, "the search answered")
    for _, missing in ipairs({ "SendSearchQuery", "GetItemKeyInfo", "GetNumItemSearchResults", "GetItemSearchResultInfo" }) do
        c = boot({ noAuction = { missing } })
        local ok, res = pcall(queueSearch)
        check(ok, missing .. ": no error " .. tostring(res))
        c.advance(10)
        equal(res.failed, 1, missing .. ": failed")
        equal(#c.ah.searches, 0, missing .. ": no search")
    end
end)

test("queue IsIdle: idle with nothing queued, busy while a browse or a search is in flight or waiting", function()
    local c = boot()
    equal(TC.AuctionQueue.IsIdle(), true, "idle at the start")
    queueSearch()
    equal(TC.AuctionQueue.IsIdle(), false, "busy while the search waits for key info")
    c.advance(1)
    equal(TC.AuctionQueue.IsIdle(), true, "idle once answered")
    queueBrowse("Willow")
    equal(TC.AuctionQueue.IsIdle(), false, "busy while a browse is in flight")
end)

---------------------------------------------------------------- Scan

-- A scan of feet; the record keeps every onProgress and the done answer.
-- In the default fixture item <id>*10+n carries appearance <id>.
local function runScan(c, seconds)
    local r = { progress = {}, done = 0 }
    TC.Scan.Run("feet", function(found, pages)
        r.progress[#r.progress + 1] = pages
        r.lastFound = found
    end, function(result, reason)
        r.done, r.result, r.reason = r.done + 1, result, reason
    end)
    c.advance(seconds or 30)
    return r
end

test("scan: one browse with the feet filter entries, the sort pair, no search text and no uncollected-only filter", function()
    local c = boot()
    c.ah.listings = { listing("Item 10011", 10011, 100) }
    local r = runScan(c)
    equal(#c.ah.sends, 1, "browses")
    local q = c.ah.sends[1].query
    equal(q.searchString, "", "search text")
    equal(#q.sorts, 2, "sort entries")
    equal(q.sorts[1].sortOrder, 0, "first sort Price")
    equal(q.sorts[2].sortOrder, 1, "second sort Name")
    equal(q.sorts[1].reverseSort, false, "price ascending")
    equal(type(q.filters), "table", "filters")
    equal(#q.filters, 0, "filters (no uncollected only)")
    equal(#q.itemClassFilters, 4, "filter entries")
    for i, entry in ipairs(q.itemClassFilters) do
        equal(entry.classID, 4, "entry " .. i .. " class Armor")
        equal(entry.subClassID, i, "entry " .. i .. " subclass Cloth, Leather, Mail, Plate")
        equal(entry.inventoryType, 8, "entry " .. i .. " IndexFeetType")
    end
    equal(r.done, 1, "done calls")
    check(r.result, "a result, got the failure " .. tostring(r.reason))
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("scan: every page is read to the end and onProgress follows each page with the pages read", function()
    local c = boot()
    c.ah.pageSize = 2
    for i = 1, 5 do c.ah.listings[i] = listing("Item " .. (10001 + i * 10), 10001 + i * 10, i * 100) end
    local r = runScan(c)
    equal(#c.ah.sends, 1, "browses")
    equal(#c.ah.more, 2, "requests for more")
    equal(table.concat(r.progress, ","), "1,2,3", "pages read at each onProgress")
    equal(r.result.pages, 3, "pages of the result")
    local n = 0
    for _ in pairs(r.result.appearances) do n = n + 1 end
    equal(n, 5, "appearances found")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("scan: rows group by appearance with the lowest price by comparing; rows without an appearance are dropped; a repeated row counts once", function()
    local c = boot()
    c.ah.pageSize = 2
    c.ah.listings = {
        listing("Item 10011", 10011, 300, { totalQuantity = 2 }),
        listing("Item 10021", 10021, 400),
        -- page 2: the row at the seam again, a cheaper variant of 1001's other item, a row without appearance
        listing("Item 10021", 10021, 400),
        listing("Item 10012", 10012, 250, { itemSuffix = 7 }),
        listing("Unknown", 999, 10),
    }
    local r = runScan(c)
    local found = r.result.appearances
    equal(found[999], nil, "no group for the row without appearance")
    local n = 0
    for _ in pairs(found) do n = n + 1 end
    equal(n, 2, "appearances found")
    equal(found[1001].minPrice, 250, "1001's lowest price, from the later page")
    equal(#found[1001].rows, 2, "1001's item variants")
    equal(found[1001].rows[1].minPrice, 250, "1001's rows cheapest first")
    equal(found[1001].rows[2].totalQuantity, 2, "quantity kept")
    equal(#found[1002].rows, 1, "the repeated row counted once")
    equal(found[1002].minPrice, 400, "1002's price")
end)

test("scan: a failure, a cut-off at 60 pages and a missing call answer as failed", function()
    local c = boot()
    c.ah.fail = true
    local r = runScan(c)
    equal(r.done, 1, "done calls on failure")
    equal(r.result, nil, "no result on failure")
    check(tostring(r.reason):find("browse failure"), "failure reason, got " .. tostring(r.reason))

    c = boot()
    c.ah.pageSize = 1
    for i = 1, 61 do c.ah.listings[i] = listing("Item 10011", 10011, i, { itemSuffix = i }) end
    r = runScan(c, 120)
    equal(1 + #c.ah.more, 60, "pages read before the cut")
    equal(r.done, 1, "done calls on a cut-off")
    equal(r.result, nil, "no result on a cut-off")
    check(tostring(r.reason):find("60 pages"), "cut-off reason, got " .. tostring(r.reason))

    for _, opts in ipairs({ { noItemTransmog = true }, { noScanEnums = true }, { noAuctionHouse = true } }) do
        c = boot(opts)
        local ok, res = pcall(runScan, c)
        check(ok, "no error with " .. next(opts) .. ": " .. tostring(res))
        equal(res.done, 1, "done calls with " .. next(opts))
        equal(res.result, nil, "no result with " .. next(opts))
        equal(#c.ah.sends, 0, "browses with " .. next(opts))
    end
end)

test("scan: reads no item data, and resolves each row's appearance once", function()
    local c = boot()
    c.ah.pageSize = 2
    for i = 1, 8 do c.ah.listings[i] = listing("Item " .. (10001 + i * 10), 10001 + i * 10, i * 100) end
    local info, loads, resolved = c.itemInfoCalls, #c.loadRequests, c.transmogInfoCalls
    local r = runScan(c)
    equal(table.concat(r.progress, ","), "1,2,3,4", "four pages")
    equal(c.itemInfoCalls - info, 0, "C_Item.GetItemInfo calls during the scan")
    equal(#c.loadRequests - loads, 0, "RequestLoadItemDataByID calls during the scan")
    equal(c.transmogInfoCalls - resolved, 8, "C_TransmogCollection.GetItemInfo calls for 8 rows")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("scan: the grouped result persists across pages", function()
    local c = boot()
    c.ah.pageSize = 2
    for i = 1, 4 do c.ah.listings[i] = listing("Item " .. (10001 + i * 10), 10001 + i * 10, i * 100) end
    local tables = {}
    TC.Scan.Run("feet", function(found) tables[#tables + 1] = found end, function() end)
    c.advance(30)
    equal(#tables, 2, "pages")
    check(tables[1] == tables[2], "the same grouped table on every page")
end)

test("scan: a row without a buyout price is dropped; an appearance with only such rows is not for sale", function()
    local c = boot()
    c.ah.listings = {
        listing("Item 10011", 10011, 0),
        listing("Item 10012", 10012, 500, { itemSuffix = 1 }),
        listing("Item 10021", 10021, 0),
    }
    local found = runScan(c).result.appearances
    equal(found[1001].minPrice, 500, "1001's price is the buyout one")
    equal(#found[1001].rows, 1, "1001's item variants")
    equal(found[1002], nil, "1002 has only a row at 0")
end)

---------------------------------------------------------------- Appearance source

test("List gives head in Collections' order, without hidden visuals", function()
    local c = boot({ appearances = {
        { id = 1, uiOrder = 3, sources = { 11 }, classes = { [9] = true } },
        { id = 2, uiOrder = 1, sources = { 21 }, classes = { [9] = true } },
        { id = 3, uiOrder = 5, sources = { 31 }, collectedSource = 31, classes = { [9] = true } },
        { id = 4, uiOrder = 2, sources = { 41 }, classes = { [9] = true }, hide = true },
        { id = 5, uiOrder = 4, sources = { 51, 52 }, collectedSource = 52, classes = { [9] = true } },
    } })
    local list = TC.Appearances.List("head")
    -- without minIlvl: collected first, then uiOrder descending
    equal(ids(list), "3,5,1,2", "order")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("List orders by minIlvl ascending when the client gives it, as this client's comparator does", function()
    boot({ appearances = {
        { id = 1, uiOrder = 1, minIlvl = 30, sources = { 11 }, classes = { [9] = true } },
        { id = 2, uiOrder = 9, minIlvl = 10, sources = { 21 }, classes = { [9] = true } },
        { id = 3, uiOrder = 5, minIlvl = 20, sources = { 31 }, classes = { [9] = true } },
        { id = 4, uiOrder = 0, minIlvl = 40, sources = { 41 }, collectedSource = 41, classes = { [9] = true } },
    } })
    equal(ids(TC.Appearances.List("head")), "4,2,3,1", "order")
end)

test("List keeps the client's order when CollectionWardrobeUtil is absent", function()
    boot({ noCompare = true, appearances = {
        { id = 1, uiOrder = 3, sources = { 11 }, classes = { [9] = true } },
        { id = 2, uiOrder = 1, sources = { 21 }, collectedSource = 21, classes = { [9] = true } },
        { id = 3, uiOrder = 5, sources = { 31 }, classes = { [9] = true } },
    } })
    -- the fake client gives them by id, descending
    equal(ids(TC.Appearances.List("head")), "3,2,1", "order")
end)

test("List reads the list when Collections shows another class and writes no class filter (TC-38)", function()
    local c = boot({ classFilter = 8 })
    local list = TC.Appearances.List("head")
    equal(#list, 370, "appearances")
    equal(c.setClassCalls, nil, "SetClassFilter calls")
    equal(c.collections.classFilter, 8, "class filter after List")
end)

test("List leaves every Collections setting as it found it, for every starting value and failure", function()
    local failures = { {}, { listRaises = true }, { listNil = true }, { setClassRaises = true } }
    for _, classFilter in ipairs({ 9, 8, 1 }) do
        for _, uncollected in ipairs({ false, true }) do
            for _, collected in ipairs({ false, true }) do
                for _, search in ipairs({ "", "owl" }) do
                    for _, failure in ipairs(failures) do
                        local opts = { classFilter = classFilter, uncollectedShown = uncollected,
                            collectedShown = collected, search = search }
                        for k, v in pairs(failure) do opts[k] = v end
                        local c = boot(opts)
                        local before = c.snapshot()
                        pcall(TC.Appearances.List, "head")
                        sameState(before, c.snapshot(), ("start %d/%s/%s/%q, failure %s"):format(classFilter,
                            tostring(uncollected), tostring(collected), search, next(failure) or "none"))
                    end
                end
            end
        end
    end
end)

test("List with a missing API gives an empty list and no error", function()
    for _, opts in ipairs({ { noTransmog = true }, { noList = true }, { listNil = true } }) do
        boot(opts)
        local ok, list = pcall(TC.Appearances.List, "head")
        check(ok, "no error with " .. next(opts) .. ": " .. tostring(list))
        equal(#list, 0, "appearances with " .. next(opts))
    end
end)

test("an appearance is collected when any of its sources is, and not otherwise", function()
    local c = boot({ appearances = {
        { id = 1, sources = { 11, 12, 13 }, collectedSource = 13, uiOrder = 1, classes = { [9] = true } },
        { id = 2, sources = { 21, 22, 23 }, uiOrder = 2, classes = { [9] = true } },
        { id = 3, sources = {}, uiOrder = 3, classes = { [9] = true } },
    } })
    local list = TC.Appearances.List("head")
    local byID = {}
    for _, a in ipairs(list) do byID[a.id] = a end
    equal(TC.Appearances.IsCollected(byID[1]), true, "appearance 1 (third source collected)")
    equal(TC.Appearances.IsCollected(byID[2]), false, "appearance 2 (no source collected)")
    equal(TC.Appearances.IsCollected(byID[3]), false, "appearance 3 (no sources)")
    equal(#c.forbidden, 0, "forbidden calls: " .. table.concat(c.forbidden, ", "))
end)

test("DisplaySource gives the first source after Collections' sort", function()
    boot()
    local list = TC.Appearances.List("head")
    local a = list[1]
    -- the fake's SortSources puts the highest source id first
    equal(TC.Appearances.DisplaySource(a), a.id * 10 + 3, "display source")
end)

test("DisplaySource falls back when the sorted source list is unavailable", function()
    boot({ noSortSources = true })
    local a = TC.Appearances.List("head")[1]
    equal(TC.Appearances.DisplaySource(a), a.id * 10 + 1, "first category source without SortSources")
    boot({ sourcesNil = true })
    a = TC.Appearances.List("head")[1]
    equal(TC.Appearances.DisplaySource(a), a.id * 10 + 1, "first of all sources without category sources")
end)

-- One appearance (id 1) with three sources; the items are the test's.
local function itemsFixture(opts)
    opts.appearances = { { id = 1, uiOrder = 1, sources = { 11, 12, 13 }, classes = { [9] = true } } }
    local c = boot(opts)
    local r = { calls = 0 }
    r.call = function()
        TC.Appearances.Items({ id = 1, slot = "feet" }, function(items)
            r.calls, r.items, r.at = r.calls + 1, items, c.now
        end)
    end
    return c, r
end

test("Items drops duplicate items and gives name, quality and bind type", function()
    local c, r = itemsFixture({ sourceItems = { [11] = 501, [12] = 501, [13] = 502 }, items = {
        [501] = { name = "Willow Boots", quality = 1, bindType = 2, subType = "Cloth" },
        [502] = { name = "Ivy Boots", quality = 3, bindType = 1, subType = "Cloth" },
    } })
    r.call()
    c.advance(3)
    equal(r.calls, 1, "done calls")
    equal(#r.items, 2, "items")
    equal(r.items[1].itemID, 501, "first item")
    equal(r.items[1].name, "Willow Boots", "first name")
    equal(r.items[2].quality, 3, "second quality")
    equal(r.items[2].bindType, 1, "second bind type")
    check(r.items[1].loaded and r.items[2].loaded, "both loaded")
    equal(#c.forbidden, 0, "forbidden calls: " .. table.concat(c.forbidden, ", "))
end)

test("Items waits for a name that loads late and answers as soon as it is in", function()
    local c, r = itemsFixture({ items = {
        [11] = { name = "A", quality = 2, bindType = 2 }, [12] = { name = "B", quality = 2, bindType = 2, load = 1.2 },
        [13] = { name = "C", quality = 2, bindType = 0 },
    } })
    local start = c.now
    r.call()
    c.advance(1)
    equal(r.calls, 0, "done before the late name loaded")
    c.advance(0.5)
    equal(r.calls, 1, "done once it loaded")
    check(r.at - start < 1.3, "answered when the name came, at " .. (r.at - start))
    equal(r.items[2].name, "B", "the late name")
    check(r.items[2].loaded, "the late item marked loaded")
end)

test("Items answers once, at most 2 s after the call, and marks the items that never loaded", function()
    local c, r = itemsFixture({ items = {
        [11] = { name = "A", quality = 2, bindType = 2 }, [12] = { load = "never" }, [13] = { load = 30 },
    } })
    local start = c.now
    r.call()
    c.advance(1.9)
    equal(r.calls, 0, "done before 2 s")
    c.advance(0.2)
    equal(r.calls, 1, "done by 2 s")
    check(r.at - start <= 2, "answered within 2 s, at " .. (r.at - start))
    equal(r.items[1].loaded, true, "loaded item")
    equal(r.items[2].loaded, false, "item that never loads")
    equal(r.items[3].loaded, false, "item that loads too late")
    equal(r.items[2].name, nil, "no name for it")
    c.advance(60)
    equal(r.calls, 1, "done calls after the late item loaded")
end)

-- Testpass-1 B1: "invalid key to 'next'" at TC_Appearances.lua:612 when a
-- waiter's done asked for more items (a click's next check) while the
-- ITEM_DATA_LOAD_RESULT handler walked the waiters.
local function itemsWalk(raises)
    local appearances, sourceItems = {}, {}
    for i = 1, 12 do
        appearances[i] = { id = i, uiOrder = i, sources = { i * 10 + 1 }, classes = { [9] = true } }
        -- 1 to 8 wait on the item that fails; 9 to 12 on items that load late
        sourceItems[i * 10 + 1] = i <= 8 and 223250 or 600 + i
    end
    local items = { [223250] = { load = "fail" } }
    for i = 9, 12 do items[600 + i] = { name = "Late " .. i, quality = 2, bindType = 2, load = 5 } end
    local c = boot({ appearances = appearances, sourceItems = sourceItems, items = items })
    local answers, next9 = {}, 9
    for i = 1, 8 do
        TC.Appearances.Items({ id = i, slot = "head" }, function(got)
            answers[i] = (answers[i] or 0) + 1
            equal(got[1].failed, true, "waiter " .. i .. ": the item marked failed")
            -- new work while the walk runs, as a queued check starts
            if next9 <= 12 then
                local id = next9
                next9 = next9 + 1
                TC.Appearances.Items({ id = id, slot = "head" }, function() answers[id] = (answers[id] or 0) + 1 end)
            end
            if raises and i % 3 == 0 then error("fake: a waiter's done raised") end
        end)
    end
    local ok, err = pcall(c.advance, 0.2)
    check(ok, "no error from the item data handler, got " .. tostring(err))
    for i = 1, 8 do equal(answers[i], 1, "waiter " .. i .. " answered at the failure") end
    if raises then
        equal(#c.errors, 2, "each raising done reported through the error handler")
        for _, e in ipairs(c.errors) do check(e:find("a waiter's done raised", 1, true), "only the done's error, got " .. e) end
    else
        equal(#c.errors, 0, "errors reported")
    end
    c.advance(6)
    for i = 9, 12 do equal(answers[i], 1, "waiter " .. i .. " registered during the walk answered") end
    for i = 1, 8 do equal(answers[i], 1, "waiter " .. i .. " answered once") end
end

test("Items: every waiter is answered when an item fails, though a done asks for more items", function()
    itemsWalk(false)
end)

test("Items: a waiter's done that raises is reported and stops no other waiter", function()
    itemsWalk(true)
end)

---------------------------------------------------------------- Check

local BOE, BOP, QUEST = 2, 1, 4
-- An appearance (id 1) whose sources carry the given items, one source each:
-- defs is a list of { itemID, name, bindType, load }.
local function checkClient(defs, listings, opts)
    opts = opts or {}
    local sources, sourceItems, items = {}, {}, {}
    for i, d in ipairs(defs) do
        sources[i] = 100 + i
        sourceItems[100 + i] = d[1]
        items[d[1]] = { name = d[2], quality = 2, bindType = d[3], subType = "Cloth", load = d[4] }
    end
    opts.appearances = opts.appearances or { { id = 1, uiOrder = 1, sources = sources, classes = { [9] = true } } }
    opts.sourceItems, opts.items = sourceItems, items
    local c = boot(opts)
    c.ah.listings = listings or {}
    return c
end
local function runCheck(c, seconds)
    local r = { calls = 0 }
    TC.Check.Run({ id = 1, slot = "feet" }, function(result) r.calls, r.result = r.calls + 1, result end)
    c.advance(seconds or 10)
    return r
end
local function sentNames(c)
    local out = {}
    for i, s in ipairs(c.ah.sends) do out[i] = s.query.searchString end
    return table.concat(out, "|")
end

test("check: bind-on-pickup and quest items are not looked up", function()
    local c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Bound Boots", BOP }, { 503, "Quest Boots", QUEST } })
    local r = runCheck(c)
    equal(sentNames(c), "Willow Boots", "names browsed")
    equal(r.calls, 1, "done calls")
    equal(#r.result.items, 1, "tradeable items")
    equal(r.result.outcome, "not for sale", "outcome")
end)

test("check: an appearance with no tradeable item sends nothing and cannot be sold", function()
    local c = checkClient({ { 502, "Bound Boots", BOP }, { 503, "Quest Boots", QUEST } })
    local r = runCheck(c)
    equal(#c.ah.sends, 0, "sends")
    equal(r.calls, 1, "done calls")
    equal(r.result.outcome, "cannot be sold", "outcome")
end)

test("check: one browse per distinct name, sorted by price then name, with no category filter", function()
    local c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Willow Boots", 0 }, { 503, "Ivy Boots", BOE } })
    runCheck(c)
    equal(sentNames(c), "Willow Boots|Ivy Boots", "names browsed")
    for _, s in ipairs(c.ah.sends) do
        local q = s.query
        equal(#q.sorts, 2, "sort entries")
        equal(q.sorts[1].sortOrder, 0, "first sort Price")
        equal(q.sorts[2].sortOrder, 1, "second sort Name")
        equal(q.sorts[1].reverseSort, false, "price ascending")
        equal(type(q.filters), "table", "filters")
        equal(q.itemClassFilters, nil, "itemClassFilters field")
    end
end)

test("check: rows of other items are dropped, a repeated row counts once, cheapest first", function()
    local c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Boots", BOE } }, {
        listing("Willow Boots", 501, 300, { totalQuantity = 3 }),
        listing("Willow Boots of the Owl", 501, 100, { itemSuffix = 7 }),
        listing("Simple Willow Boots", 999, 50),
        listing("Boots", 502, 200),
    })
    local r = runCheck(c)
    -- "Boots" matches every listing, so 501's rows come back twice
    equal(#c.ah.sends, 2, "browses")
    local result = r.result
    equal(result.outcome, "found", "outcome")
    equal(#result.rows, 3, "rows kept")
    local prices = {}
    for i, row in ipairs(result.rows) do prices[i] = row.minPrice end
    equal(table.concat(prices, ","), "100,200,300", "prices, cheapest first")
    equal(result.rows[1].itemKey.itemSuffix, 7, "cheapest variant")
    equal(result.rows[3].totalQuantity, 3, "quantity")
    equal(result.rows[1].name, "Willow Boots", "the item's own name on a row")
    equal(result.leftOut, 0, "items left out")
end)

test("check: a row without a buyout price is dropped", function()
    local c = checkClient({ { 501, "Willow Boots", BOE } }, {
        listing("Willow Boots", 501, 0),
        listing("Willow Boots of the Owl", 501, 500, { itemSuffix = 7 }),
    })
    local result = runCheck(c).result
    equal(result.outcome, "found", "outcome")
    equal(#result.rows, 1, "rows kept")
    equal(result.rows[1].minPrice, 500, "the buyout price")
    c = checkClient({ { 501, "Willow Boots", BOE } }, { listing("Willow Boots", 501, 0) })
    equal(runCheck(c).result.outcome, "not for sale", "only a row at 0")
end)

test("check: the outcomes of A7", function()
    -- not for sale: every tradeable item looked up, no row
    local c = checkClient({ { 501, "Willow Boots", BOE } }, { listing("Other", 7, 1) })
    equal(runCheck(c).result.outcome, "not for sale", "nothing listed")

    -- could not check: a query failed and nothing was found
    c = checkClient({ { 501, "Willow Boots", BOE } })
    c.ah.silent = true
    local r = runCheck(c)
    equal(r.result.outcome, "could not check", "silent server")
    equal(r.result.queryFailed, true, "query failed")
    check(r.result.error and r.result.error:find("no answer"), "the error text, got " .. tostring(r.result.error))

    -- could not check: an item's name never loaded and nothing was found
    c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Ivy Boots", BOE, "never" } })
    r = runCheck(c)
    equal(r.result.outcome, "could not check", "an item never loaded")
    equal(r.result.queryFailed, false, "no query failed")
    equal(r.result.leftOut, 1, "items left out")
    equal(r.result.total, 2, "tradeable items")
    equal(sentNames(c), "Willow Boots", "the loaded name still looked up")

    -- found, with items left out
    c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Ivy Boots", BOE, "never" } },
        { listing("Willow Boots", 501, 500) })
    r = runCheck(c)
    equal(r.result.outcome, "found", "found with an item left out")
    equal(r.result.leftOut, 1, "items left out")

    -- found, though a later browse failed
    c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Ivy Boots", BOE } }, { listing("Willow Boots", 501, 500) })
    TC.Check.Run({ id = 1, slot = "feet" }, function(result) r.result = result end)
    c.advance(0.3)
    c.ah.fail = true
    c.advance(10)
    equal(r.result.outcome, "found", "found, second browse failed")
    equal(r.result.leftOut, 1, "items left out after the failure")
end)

test("check: more than 10 tradeable names sends 10 and reports the rest", function()
    local defs = {}
    for i = 1, 12 do defs[i] = { 500 + i, "Boots " .. string.char(64 + i), BOE } end
    local c = checkClient(defs)
    local r = runCheck(c, 30)
    equal(#c.ah.sends, 10, "browses")
    equal(r.result.leftOut, 2, "items left out")
    equal(r.result.total, 12, "tradeable items")
    equal(r.result.outcome, "could not check", "outcome with nothing found")
end)

test("check: a missing auction call ends as could not check with no error", function()
    local c = checkClient({ { 501, "Willow Boots", BOE } }, nil, { noAuctionHouse = true })
    local ok, r = pcall(runCheck, c)
    check(ok, "no error: " .. tostring(r))
    equal(r.result.outcome, "could not check", "outcome")
end)

test("check: CancelAll stops a check before its browses and after", function()
    local c = checkClient({ { 501, "Willow Boots", BOE, 1 } }, { listing("Willow Boots", 501, 500) })
    local r = { calls = 0 }
    TC.Check.Run({ id = 1, slot = "feet" }, function() r.calls = r.calls + 1 end)
    TC.Check.CancelAll()
    TC.AuctionQueue.CancelAll()
    c.advance(10)
    equal(#c.ah.sends, 0, "sends after a cancel while items load")
    equal(r.calls, 0, "done calls")
end)

test("check: a name browse cut off at 5 pages counts its items as not looked up unless a row of theirs matched", function()
    -- the item's row is on page 7 of 7
    local listings = {}
    for i = 1, 6 do listings[i] = listing("Boots filler " .. i, 600 + i, i) end
    listings[7] = listing("Boots", 501, 100)
    local c = checkClient({ { 501, "Boots", BOE } }, listings)
    c.ah.pageSize = 1
    local r = runCheck(c, 30)
    equal(1 + #c.ah.more, 5, "pages read")
    equal(r.result.outcome, "could not check", "outcome with the row beyond page 5")
    equal(r.result.leftOut, 1, "items left out")
    -- two items of one name: one has a row on page 1, the other none in 5 pages
    listings = { listing("Boots", 501, 100) }
    for i = 1, 6 do listings[#listings + 1] = listing("Boots filler " .. i, 600 + i, 200 + i) end
    c = checkClient({ { 501, "Boots", BOE }, { 502, "Boots", BOE } }, listings)
    c.ah.pageSize = 1
    r = runCheck(c, 30)
    equal(r.result.outcome, "found", "found with a row in the pages read")
    equal(r.result.leftOut, 1, "the item without a row left out")
end)

test("check: a foreign browse 0.1 s after ours ends as could not check and fails what is queued behind", function()
    local c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Ivy Boots", BOE } },
        { listing("Willow Boots", 501, 500), listing("Ivy Boots", 502, 600) })
    local r = { calls = 0 }
    TC.Check.Run({ id = 1, slot = "feet" }, function(result) r.calls, r.result = r.calls + 1, result end)
    c.advance(0.1)
    -- another addon browses for the same name, so its result event carries our item's row
    c.foreignBrowse({ searchString = "Willow Boots", sorts = {}, filters = {} })
    c.advance(10)
    equal(r.calls, 1, "done calls")
    equal(r.result.outcome, "could not check", "outcome")
    equal(r.result.queryFailed, true, "query failed")
    equal(ownSends(c), 1, "our browses: the queued name not sent, no retry")
end)

test("check: an item whose data fails to load does not hold the check for 2 s and is not looked up", function()
    local c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Ivy Boots", BOE, "fail" } })
    local start = c.now
    local r = runCheck(c, 0.5)
    equal(#c.ah.sends, 1, "browses within 0.5 s")
    check(c.ah.sends[1].at - start < 0.2, "sent after the failed load, at " .. (c.ah.sends[1].at - start))
    equal(r.calls, 1, "done calls")
    -- TC-32: an item that failed to load is not on this server, not "could not check"
    equal(r.result.outcome, "not for sale", "outcome")
    equal(r.result.leftOut, 0, "items left out")
    -- another item still loading: the check waits for it
    c = checkClient({ { 501, "Willow Boots", BOE }, { 502, "Ivy Boots", BOE, "fail" }, { 503, "Oak Boots", BOE, 1 } })
    start = c.now
    runCheck(c, 0.5)
    equal(#c.ah.sends, 0, "browses while an item still loads")
    c.advance(1)
    check(c.ah.sends[1], "a browse once it loaded")
    equal(c.ah.sends[1].at - start, 1, "the first browse when the last item loaded")
end)

---------------------------------------------------------------- Browser state

-- A client with the state's change notifications counted.
local function bootState(opts)
    local c = boot(opts)
    c.changes = 0
    TC.BrowserState.SetListener(function() c.changes = c.changes + 1 end)
    return c
end
-- The name of the slot the view's slot row marks (layout B has no slot title).
local function chosenSlot(v)
    for _, slot in ipairs(v.slots) do
        if slot.selected then return slot.name end
    end
end

-- ledger (slice B): the sweep view is gone; its look is Show Not collected,
-- For sale only and Price: low to high in the one view (forSaleView), and
-- selecting it also scanned a slot that had no kept scan and no scan
-- running (sweep). The catalogue is For sale only off and the Default sort
-- (catalogue), with the Show choice the catalogue had before, as its
-- toggle gave it back. Each call counts as the ledger entry of the test
-- it is in: "SelectMode" became these, the assertions unchanged unless
-- marked.
local showBefore
local function forSaleView()
    local v = TC.BrowserState.View()
    if not v.forSaleOnly then
        for _, e in ipairs(v.filters) do if e.selected then showBefore = e.value end end
    end
    TC.BrowserState.SetFilter("notCollected")
    TC.BrowserState.SetForSaleOnly(true)
    TC.BrowserState.SetSort("priceLow")
end
local function sweep()
    forSaleView()
    local status = TC.BrowserState.View().status
    if not (status:find("^Scanned") or status:find("^Scanning")) then TC.BrowserState.ScanAgain() end
end
-- ledger (slice B): the sweep view's scan on a slot change is Scan when
-- shown's, which needs the tab shown (Enter) and the setting on.
local function shownScanning()
    TC.BrowserState.SetScanWhenShown(true)
    TC.BrowserState.Enter()
end
local function catalogue()
    if not TC.BrowserState.View().forSaleOnly then return end
    TC.BrowserState.SetForSaleOnly(false)
    TC.BrowserState.SetSort("default")
    if showBefore then TC.BrowserState.SetFilter(showBefore) end
end

-- ledger (slice B): the view has no mode; with the old saved start Show is
-- Not collected; the status line says the slot is not scanned (the
-- defaults with nothing saved: "slice B saved: ..." tests).
test("start state: Head, Filter Not collected as saved, page 1", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    local v = TC.BrowserState.View()
    equal(v.mode, nil, "no mode")
    equal(chosenSlot(v), "Head", "slot title")
    equal(v.filter, "Not collected", "Filter")
    equal(v.page, 1, "page")
    equal(v.status, "Not scanned yet", "status line")
    equal(#v.tiles, 24, "tiles on page 1")
    for _, tile in ipairs(v.tiles) do
        check(tile.collected == false, "no collected tile under Not collected")
        equal(tile.strip, nil, "no strip while nothing is known")
    end
    equal(c.changes, 1, "notifications for the first Refresh")
end)

test("each Filter value narrows as specified and returns to page 1", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    TC.BrowserState.NextPage()
    local v = TC.BrowserState.View()
    equal(v.page, 2, "page after NextPage")
    equal(v.count, "365 appearances", "count under Not collected")
    equal(v.pageText, "Page 2 / 16", "page text under Not collected")

    TC.BrowserState.SetFilter("collected")
    v = TC.BrowserState.View()
    equal(v.page, 1, "page after the Filter changed")
    equal(v.count, "5 appearances", "count under Collected")
    equal(#v.tiles, 5, "tiles under Collected")
    for _, tile in ipairs(v.tiles) do check(tile.collected == true, "every tile collected under Collected") end
    equal(v.paging, false, "paging with one page")

    TC.BrowserState.NextPage()
    TC.BrowserState.SetFilter("all")
    v = TC.BrowserState.View()
    equal(v.page, 1, "page after the Filter changed to All")
    equal(v.count, "370 appearances", "count under All")
    equal(v.pageText, "Page 1 / 16", "page text under All (370 / 24 rounds up)")
    equal(v.paging, true, "paging with 16 pages")
    -- Collections' order puts the collected ones first
    for i = 1, 5 do check(v.tiles[i].collected, "tile " .. i .. " collected and first") end
    check(not v.tiles[6].collected, "tile 6 not collected")
end)

test("24 tiles a page, the last page holds the rest, and paging stops at both ends", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    local before = c.changes
    TC.BrowserState.PreviousPage()
    equal(TC.BrowserState.View().page, 1, "previous on page 1")
    equal(c.changes, before, "no notification for previous on page 1")
    for _ = 1, 20 do TC.BrowserState.NextPage() end
    local v = TC.BrowserState.View()
    equal(v.page, 16, "next stops on the last page")
    equal(#v.tiles, 365 - 15 * 24, "tiles on the last page")
    equal(c.changes, before + 15, "one notification per page actually turned")
    TC.BrowserState.PreviousPage()
    equal(TC.BrowserState.View().page, 15, "previous from the last page")
end)

test("count text is singular for one appearance", function()
    bootState({ appearances = { { id = 1, uiOrder = 1, sources = { 11 }, classes = { [9] = true } } } })
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    equal(TC.BrowserState.View().count, "1 appearance", "count of one")
    TC.BrowserState.SetFilter("collected")
    equal(TC.BrowserState.View().count, "0 appearances", "count of none of one")
end)

test("Filter Collected with nothing collected gives the Filter's empty state", function()
    bootState({ appearances = Fake.appearances(30, 0) })
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("collected")
    local v = TC.BrowserState.View()
    equal(#v.tiles, 0, "tiles")
    equal(v.count, "0 appearances", "count")
    equal(v.paging, false, "paging")
    check(v.empty, "an empty state")
    equal(v.empty.title, "No matches", "empty title")
    equal(v.empty.text, "No collected Head appearances for Warlock.", "empty text")
    equal(v.empty.button, "Show all", "empty button")
    TC.BrowserState.SetFilter("all")
    equal(TC.BrowserState.View().empty, nil, "Show all (Filter All) ends the empty state")
end)

test("Filter Not collected with every appearance collected gives that empty state", function()
    bootState({ appearances = Fake.appearances(30, 30) })
    TC.BrowserState.Refresh()
    local v = TC.BrowserState.View()
    equal(#v.tiles, 0, "tiles")
    equal(v.count, "0 appearances", "count")
    equal(v.empty.title, "No matches", "empty title")
    equal(v.empty.text, "Every Head appearance for Warlock is collected.", "empty text")
    equal(v.empty.button, "Show all", "empty button")
end)

-- No tiles and the empty state of a slot whose list read answered nothing
-- or raised (testpass F9), distinct from the Filter's and the search's.
local NO_APPEARANCES = "No appearances found for this slot."
local function noneFound(v, what)
    equal(#v.tiles, 0, what .. ": tiles")
    equal(v.count, "", what .. ": count text")
    check(v.empty, what .. ": an empty state")
    equal(v.empty.text, NO_APPEARANCES, what .. ": empty text")
    check(v.empty.title ~= "No matches", what .. ": not the Filter's or the search's title")
    equal(v.empty.button, nil, what .. ": no button")
    equal(v.paging, false, what .. ": paging")
    equal(v.pageText, "", what .. ": page text")
    equal(chosenSlot(v), "Head", what .. ": slot title")
end

test("testpass F9: a list read that answers nothing or raises says no appearances were found, without an error", function()
    for _, opts in ipairs({ { noTransmog = true }, { noList = true }, { listNil = true }, { appearances = {} },
        { listRaises = true } }) do
        local c = bootState(opts)
        local ok, err = pcall(TC.BrowserState.Refresh)
        check(ok, "no error from Refresh with " .. next(opts) .. ": " .. tostring(err))
        noneFound(TC.BrowserState.View(), next(opts))
        if not opts.listRaises then
            equal(#c.errors, 0, next(opts) .. ": nothing reported")
            equal(TC.BrowserState.lastError, nil, next(opts) .. ": no error recorded")
        end
    end
end)

test("testpass F9: a list read that raises is recorded in lastError and reported once", function()
    local c = bootState({ listRaises = true })
    TC.BrowserState.Refresh()
    TC.BrowserState.Refresh()
    check(TC.BrowserState.lastError and TC.BrowserState.lastError:find("GetCategoryAppearances failed", 1, true),
        "the error recorded, got " .. tostring(TC.BrowserState.lastError))
    equal(#c.errors, 1, "reported once over two reads")
    check(c.errors[1]:find("GetCategoryAppearances failed", 1, true), "the read's error reported, got " .. tostring(c.errors[1]))
    noneFound(TC.BrowserState.View(), "after two failed reads")
end)

test("QA-A F2: a raise outside the list read does not say no appearances were found", function()
    local c = bootState({})
    TC.BrowserState.Refresh()
    equal(#TC.BrowserState.View().tiles, 24, "tiles after the good read")
    c.collectedRaises = true
    local ok, err = pcall(TC.BrowserState.Refresh)
    check(ok, "no error from Refresh: " .. tostring(err))
    local v = TC.BrowserState.View()
    check(not (v.empty and v.empty.text == NO_APPEARANCES), "not the no-appearances message")
    equal(#v.tiles, 24, "the grid keeps what it showed")
    check(TC.BrowserState.lastError and TC.BrowserState.lastError:find("PlayerHasTransmogItemModifiedAppearance", 1, true),
        "the error recorded, got " .. tostring(TC.BrowserState.lastError))
    TC.BrowserState.Refresh()
    equal(#c.errors, 1, "reported once over two reads")
    c.collectedRaises = false
    TC.BrowserState.Refresh()
    equal(#TC.BrowserState.View().tiles, 24, "tiles once the check works")
    equal(TC.BrowserState.View().empty, nil, "no empty state")
end)

test("an empty first read is not kept: the next Refresh reads again", function()
    local c = bootState({ listEmpty = 1 })
    TC.BrowserState.Refresh()
    noneFound(TC.BrowserState.View(), "after the empty read")
    TC.BrowserState.Refresh()
    equal(c.listCalls, 2, "list reads")
    equal(TC.BrowserState.View().count, "365 appearances", "count after the second read")
    equal(TC.BrowserState.View().empty, nil, "no empty state once read")
end)

test("a raised error from the appearance source is no list yet, and a later read fills it", function()
    local c = bootState({ listRaises = 1 })
    local ok, err = pcall(TC.BrowserState.Refresh)
    check(ok, "no error from Refresh: " .. tostring(err))
    noneFound(TC.BrowserState.View(), "after the failed read")
    TC.BrowserState.Refresh()
    equal(c.listCalls, 2, "list reads")
    equal(#TC.BrowserState.View().tiles, 24, "tiles after the later read")
end)

test("a Refresh that arrives during a Refresh reads and notifies nothing more", function()
    -- the weapon type pass on Main hand writes the class filter (TC-38)
    local c = bootState({ classFilter = 8, appearances = Fake.appearances(30, 0, Fake.CATEGORIES.Dagger) })
    local inner = 0
    local set = C_TransmogCollection.SetClassFilter
    C_TransmogCollection.SetClassFilter = function(id)
        set(id)
        inner = inner + 1
        TC.BrowserState.Refresh()
    end
    TC.BrowserState.SelectSlot("mainhand")
    c.advance(1)
    equal(inner, 10, "class filter set for nine classes and restored")
    equal(c.listCalls, 10, "list reads: the ten main hand types once")
    equal(c.changes, 2, "notifications: the slot opened empty, the pass ended")
    equal(c.collections.classFilter, 8, "class filter after Refresh")
    TC.BrowserState.Refresh()
    c.collectedSources[1030 * 10 + 1] = true
    TC.BrowserState.Refresh()
    equal(c.changes, 3, "a later Refresh still works")
end)

test("View answers the Filter text, the arrows and the empty-state action", function()
    bootState({ appearances = Fake.appearances(60, 0) })
    TC.BrowserState.Refresh()
    local v = TC.BrowserState.View()
    equal(v.filter, "Not collected", "Filter text")
    equal(v.previousEnabled, false, "previous on page 1")
    equal(v.nextEnabled, true, "next on page 1 of 3")
    TC.BrowserState.NextPage()
    TC.BrowserState.NextPage()
    v = TC.BrowserState.View()
    equal(v.previousEnabled, true, "previous on page 3")
    equal(v.nextEnabled, false, "next on the last page")
    TC.BrowserState.SetFilter("collected")
    v = TC.BrowserState.View()
    equal(v.filter, "Collected", "Filter text after the change")
    equal(type(v.empty.action), "function", "empty-state action")
    v.empty.action()
    equal(TC.BrowserState.View().filter, "All", "Filter after the empty-state action")
end)

test("the change notification fires once per change and not without one", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    equal(c.changes, 1, "first Refresh")
    TC.BrowserState.Refresh()
    equal(c.changes, 1, "Refresh with nothing changed")
    TC.BrowserState.SetFilter("notCollected")
    equal(c.changes, 1, "Filter set to its own value")
    TC.BrowserState.SetFilter("collected")
    equal(c.changes, 2, "Filter changed")
    -- an appearance becomes collected
    c.collectedSources[1370 * 10 + 1] = true
    TC.BrowserState.Refresh()
    equal(c.changes, 3, "Refresh after a collection change")
    equal(TC.BrowserState.View().count, "6 appearances", "count after the collection change")
    TC.BrowserState.Reset()
    equal(c.changes, 4, "Reset")
    local v = TC.BrowserState.View()
    -- ledger (slice B): Show is kept between visits (saved), so the new
    -- visit starts on the Collected chosen above
    equal(v.filter, "Collected", "Filter after Reset")
    equal(#v.tiles, 0, "no tiles until the next Refresh")
end)

test("the state reads the list once per visit and recomputes collected on Refresh", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    TC.BrowserState.Refresh()
    equal(c.listCalls, 1, "list reads in one visit")
    TC.BrowserState.Reset()
    TC.BrowserState.Refresh()
    equal(c.listCalls, 2, "list reads after a new visit")
end)

---------------------------------------------------------------- Browser state: checks

-- The default 370 Head appearances; every item is a loaded bind-on-equip
-- green named "Item <itemID>", one item per source (three per appearance).
-- prices puts listings up: { [tile index on page 1] = { price, ... } }, one
-- listing per price on the appearance's first item, suffix 1, 2, ...
local function checkState(prices, opts)
    local c = bootState(opts)
    TC.BrowserState.Refresh()
    local tiles = TC.BrowserState.View().tiles
    for index, list in pairs(prices or {}) do
        local itemID = tiles[index].appearance.id * 10 + 1
        for n, price in ipairs(list) do
            c.ah.listings[#c.ah.listings + 1] = listing("Item " .. itemID, itemID, price,
                { itemSuffix = n, totalQuantity = n })
        end
    end
    return c, tiles
end
local function tileOf(id)
    for _, tile in ipairs(TC.BrowserState.View().tiles) do
        if tile.appearance.id == id then return tile end
    end
end
local function click(tile) TC.BrowserState.ClickTile(tile.appearance) end
-- A click on an unchecked tile checks it; once the check ends, a second click
-- opens the kept result.
local function openChecked(c, tile)
    click(tile)
    c.advance(10)
    click(tile)
end

test("state: a click on a tile with nothing kept opens no flyout and starts one check; the strip reads, then prices", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout")
    equal(tileOf(tiles[1].appearance.id).strip, "bar", "the strip shows the reading state")
    equal(tileOf(tiles[1].appearance.id).open, false, "no gold border while it checks")
    equal(#c.ah.sends, 1, "browses sent at once (one in flight)")
    c.advance(5)
    equal(#c.ah.sends, 3, "browses: one per item name")
    v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout after the check")
    equal(v.tiles[1].strip, "price", "the strip prices")
    equal(v.tiles[1].price, "5s", "the price")
    click(tiles[1])
    v = TC.BrowserState.View()
    equal(v.list.state, "found", "the second click opens the list")
    equal(v.list.title, "1 item, cheapest first", "found title")
    equal(v.list.rows[1].forSale, "x1", "for sale text")
    equal(v.list.typeText, "Head, Cloth", "head type")
    equal(#c.ah.sends, 3, "opening a kept result sends nothing")
end)

test("state: five unchecked tiles clicked in a row open no flyout and all get results, one check at a time", function()
    local c, tiles = checkState({ [1] = { 500 }, [3] = { 900 } })
    for i = 1, 5 do
        click(tiles[i])
        equal(TC.BrowserState.View().list, nil, "no flyout after click " .. i)
    end
    equal(#c.ah.sends, 1, "one browse in flight")
    equal(tileOf(tiles[5].appearance.id).strip, "bar", "a waiting tile reads too")
    c.advance(30)
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout at the end")
    for i = 1, 5 do check(v.tiles[i].strip == "price" or v.tiles[i].strip == "not for sale", "tile " .. i .. " has a result") end
    equal(v.tiles[1].price, "5s", "tile 1")
    equal(v.tiles[3].price, "9s", "tile 3")
    equal(v.tiles[2].strip, "not for sale", "tile 2")
end)

test("state: a click on a tile whose check runs does nothing", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    click(tiles[1])
    equal(TC.BrowserState.View().list, nil, "no flyout")
    c.advance(5)
    equal(#c.ah.sends, 3, "one check, not two")
end)

test("state: a click on a kept result opens the flyout (gold border only then); closes it, moves it, or closes it for a check", function()
    local c, tiles = checkState({ [1] = { 500 }, [2] = { 600 } })
    click(tiles[1])
    click(tiles[2])
    c.advance(10)
    local sends = #c.ah.sends
    click(tiles[1])
    local v = TC.BrowserState.View()
    equal(v.list.appearance.id, tiles[1].appearance.id, "opened on a kept result")
    check(v.tiles[1].open and not v.tiles[2].open, "the border on the open tile only")
    equal(#c.ah.sends, sends, "sends nothing")
    click(tiles[2])
    equal(TC.BrowserState.View().list.appearance.id, tiles[2].appearance.id, "moved to another kept tile")
    click(tiles[3])
    v = TC.BrowserState.View()
    equal(v.list, nil, "a click on an unchecked tile closes the flyout")
    equal(v.tiles[3].strip, "bar", "and starts its check")
    check(not v.tiles[3].open and not v.tiles[2].open, "no gold border anywhere")
    equal(#c.ah.sends, sends + 1, "its check went out")
    click(tiles[3])
    equal(TC.BrowserState.View().list, nil, "a click while it checks does nothing")
    c.advance(10)
    click(tiles[2])
    check(TC.BrowserState.View().list, "open on tile 2")
    click(tiles[2])
    equal(TC.BrowserState.View().list, nil, "a click on the open tile closes it")
end)

test("state: could not check shows No answer on the strip, opens nothing, and the next click checks again", function()
    local c, tiles = checkState({ [1] = { 500 } })
    c.ah.fail = true
    click(tiles[1])
    c.advance(10)
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout opens by itself")
    equal(v.tiles[1].strip, "no answer", "the strip")
    equal(v.tiles[1].price, "No answer", "the strip's text")
    c.ah.fail = false
    local sends = #c.ah.sends
    click(tiles[1])
    v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout")
    equal(v.tiles[1].strip, "bar", "reading again")
    check(#c.ah.sends > sends, "the check went out again")
    c.advance(10)
    v = TC.BrowserState.View()
    equal(v.tiles[1].price, "5s", "a result replaces No answer")
end)

test("state: after Price this slot every click opens the flyout and sends nothing", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    local listed = TC.BrowserState.View().tiles[3].appearance.id * 10 + 1
    c.ah.listings = { listing("Item " .. listed, listed, 700) }
    TC.BrowserState.View().statusAction()
    c.advance(10)
    local sends = #c.ah.sends
    for i = 1, 3 do
        click(TC.BrowserState.View().tiles[i])
        equal(TC.BrowserState.View().list.appearance.id, TC.BrowserState.View().tiles[i].appearance.id, "tile " .. i .. " opens")
    end
    equal(#c.ah.sends, sends, "nothing sent")
    -- ledger (slice B): the sweep view is its filters and sort; a filter
    -- change keeps the open flyout while its tile is on the page (the toggle
    -- closed it), so it is closed first
    TC.BrowserState.CloseList()
    sweep()
    click(TC.BrowserState.View().tiles[1])
    equal(TC.BrowserState.View().list.appearance.id, TC.BrowserState.View().tiles[1].appearance.id, "the sweep view opens too")
    equal(#c.ah.sends, sends, "nothing sent in the sweep view")
end)

test("state: a kept result is shown again without a new check", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[2])
    c.advance(5)
    local sends = #c.ah.sends
    click(tiles[1])
    c.advance(5)
    equal(#c.ah.sends, sends, "browses for a tile with a kept result")
    local v = TC.BrowserState.View()
    equal(v.list.state, "found", "the kept result in the list")
    equal(v.list.appearance.id, tiles[1].appearance.id, "the list on the clicked tile")
    equal(v.tiles[2].strip, "not for sale", "the other tile's strip")
    equal(v.tiles[2].price, "Not for sale", "the other tile's strip text")
end)

test("state: money text on the tile and in the list, with zero parts left out", function()
    local c, tiles = checkState({ [1] = { 4876312 }, [2] = { 10005, 500000, 4876312 }, [3] = { 1000000 }, [4] = { 880075 },
        [5] = { 0 }, [6] = { 1000050 } })
    for i = 1, 6 do click(tiles[i]); c.advance(5) end
    local v = TC.BrowserState.View()
    equal(v.tiles[5].price, "Not for sale", "a row at 0 is not for sale")
    equal(v.tiles[6].price, "100g", "100g 0s 50c on a tile")
    equal(v.tiles[1].price, "487g 63s", "487g 63s 12c on a tile")
    equal(v.tiles[2].price, "1g 5c", "1g 0s 5c on a tile")
    equal(v.tiles[3].price, "100g", "exactly 100 gold on a tile")
    equal(v.tiles[4].price, "88g 75c", "88g 0s 75c on a tile keeps copper below 100 gold")
    click(tiles[2])
    v = TC.BrowserState.View()
    equal(v.list.title, "3 items, cheapest first", "found title")
    equal(v.list.rows[1].price, "1g 5c", "row 1")
    equal(v.list.rows[2].price, "50g", "row 2")
    equal(v.list.rows[3].price, "487g 63s 12c", "487g 63s 12c in full in the list")
    equal(v.list.rows[3].forSale, "x3", "row 3 quantity")
    local parts = v.tiles[1].money
    equal(#parts, 2, "coin parts on the tile")
    equal(parts[1].amount .. parts[1].coin .. parts[2].amount .. parts[2].coin, "487gold63silver", "coin parts")
end)

test("state: could not check leaves the strip as it was and keeps the error text", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    c.ah.silent = true
    TC.BrowserState.CheckAgain()
    c.advance(20)
    local v = TC.BrowserState.View()
    equal(v.list.state, "could not check", "list state")
    equal(v.list.title, "The auction house did not answer.", "list text")
    equal(v.list.foot.button, "Check again", "Check again kept")
    equal(v.tiles[1].price, "5s", "strip kept from the earlier check")
    check(tostring(TC.BrowserState.lastError):find("no answer"), "last error, got " .. tostring(TC.BrowserState.lastError))
    click(tiles[2])
    c.advance(20)
    equal(TC.BrowserState.View().tiles[2].strip, "no answer", "a failed first check keeps nothing: the strip says No answer")
end)

test("state: a first check whose items never load keeps nothing, opens nothing and sends nothing", function()
    local c, tiles = checkState(nil, { items = { [10061] = { load = "never" }, [10062] = { load = "never" },
        [10063] = { load = "never" } } })
    check(tiles[1].appearance.id == 1006, "fixture: tile 1 is appearance 1006")
    click(tiles[1])
    c.advance(5)
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout for a check that kept nothing")
    equal(v.tiles[1].strip, "no answer", "the strip says No answer")
    equal(#c.ah.sends, 0, "browses without names")
end)

test("state: found with items left out says so in the foot; not for sale lists the names", function()
    local c, tiles = checkState({ [1] = { 700 } }, { items = { [10062] = { load = "never" } } })
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    local v = TC.BrowserState.View()
    equal(v.list.state, "found", "list state")
    equal(v.list.foot.note, "Could not check 1 of 3 items.", "foot note")
    click(tiles[2])
    c.advance(5)
    click(tiles[2])
    v = TC.BrowserState.View()
    equal(v.list.state, "not for sale", "list state")
    equal(v.list.title, "Not for sale right now", "title")
    equal(v.list.text, "No item with this appearance is on the auction house.", "text")
    equal(#v.list.rows, 3, "names of the items looked up")
end)

test("state: a click on the open tile closes it and reads nothing; a click on another tile moves the list", function()
    local c, tiles = checkState()
    click(tiles[1])
    click(tiles[2])
    c.advance(10)
    click(tiles[1])
    local changes, sends = c.changes, #c.ah.sends
    click(tiles[1])
    equal(c.changes, changes + 1, "one notification for a click on the open tile")
    equal(TC.BrowserState.View().list, nil, "the flyout closed")
    equal(#c.ah.sends, sends, "browses for a click on the open tile")
    click(tiles[1])
    click(tiles[2])
    local v = TC.BrowserState.View()
    equal(v.list.appearance.id, tiles[2].appearance.id, "the list moved")
    check(v.tiles[2].open and not v.tiles[1].open, "the open marker moved")
end)

test("state: Check again reads again and replaces the result", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    c.ah.listings[1].minPrice = 900
    local sends = #c.ah.sends
    TC.BrowserState.CheckAgain()
    equal(TC.BrowserState.View().list.state, "checking", "list state during Check again")
    c.advance(5)
    equal(#c.ah.sends, sends + 3, "browses for Check again")
    equal(TC.BrowserState.View().tiles[1].price, "9s", "strip after Check again")
end)

test("state: the list closes when the Filter removes its appearance", function()
    local c, tiles = checkState()
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    TC.BrowserState.SetFilter("all")
    check(TC.BrowserState.View().list, "still open: All keeps it")
    TC.BrowserState.SetFilter("collected")
    equal(TC.BrowserState.View().list, nil, "closed by Collected")
    -- a collection change that removes it from Not collected
    TC.BrowserState.SetFilter("notCollected")
    click(TC.BrowserState.View().tiles[1])
    local id = TC.BrowserState.View().list.appearance.id
    c.collectedSources[id * 10 + 1] = true
    TC.BrowserState.Refresh()
    equal(TC.BrowserState.View().list, nil, "closed when it became collected")
end)

test("state: the foot's two age forms", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    equal(TC.BrowserState.View().list.foot.age, "Checked just now", "age under a minute")
    c.advance(4 * 60)
    equal(TC.BrowserState.View().list.foot.age, "Checked 4 min ago", "age after four minutes")
end)

test("state: leaving the tab during a check discards the unfinished result and keeps finished ones", function()
    local c, tiles = checkState({ [1] = { 500 }, [2] = { 600 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[2])
    c.advance(0.3)
    TC.BrowserState.Leave()
    local sends = #c.ah.sends
    c.advance(20)
    equal(#c.ah.sends, sends, "browses after leaving")
    local v = TC.BrowserState.View()
    equal(v.tiles[1].price, "5s", "finished result kept")
    equal(v.tiles[2].strip, nil, "unfinished result discarded")
    equal(v.list, nil, "no flyout")
    click(tiles[1])
    equal(#c.ah.sends, sends, "no browse for the kept tile after coming back")
end)

test("state: closing the auction window discards everything and cancels the queue", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[2])
    c.advance(0.3)
    local sends = #c.ah.sends
    c.fire("AUCTION_HOUSE_CLOSED")
    TC.BrowserState.Reset()
    c.advance(20)
    equal(#c.ah.sends, sends, "browses after closing")
    TC.BrowserState.Refresh()
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no list")
    for _, tile in ipairs(v.tiles) do equal(tile.strip, nil, "strip after closing") end
end)

test("state: the change notification fires once per change", function()
    local c, tiles = checkState({ [1] = { 500 } })
    local before = c.changes
    click(tiles[1])
    equal(c.changes, before + 1, "one notification for the click")
    c.advance(5)
    equal(c.changes, before + 2, "one more when the result arrives")
    click(tiles[1])
    equal(c.changes, before + 3, "one for opening it")
    TC.BrowserState.CheckAgain()
    equal(c.changes, before + 4, "one for Check again")
    c.advance(5)
    equal(c.changes, before + 5, "one for its result")
    TC.BrowserState.CloseList()
    equal(c.changes, before + 6, "one for closing")
    TC.BrowserState.CloseList()
    TC.BrowserState.CheckAgain()
    equal(c.changes, before + 6, "none for closing a closed list or Check again without one")
end)

test("state: a second click while a check runs waits behind it; both results are kept", function()
    local c, tiles = checkState({ [1] = { 500 }, [2] = { 600 } })
    click(tiles[1])
    click(tiles[2])
    equal(TC.BrowserState.View().list, nil, "no flyout for either")
    equal(TC.BrowserState.View().tiles[2].strip, "bar", "the second tile waits and reads")
    c.advance(0.9)
    -- tile 1's three names go first
    local first = tiles[1].appearance.id * 10
    for i = 1, 3 do equal(c.ah.sends[i].query.searchString, "Item " .. (first + i), "send " .. i) end
    c.advance(10)
    equal(#c.ah.sends, 6, "browses")
    local v = TC.BrowserState.View()
    equal(v.tiles[1].price, "5s", "first result kept")
    equal(v.tiles[2].price, "6s", "second result kept")
end)

test("state: the last error of a failed list read is kept", function()
    bootState({ listRaises = 1 })
    TC.BrowserState.Refresh()
    check(tostring(TC.BrowserState.lastError):find("GetCategoryAppearances failed"),
        "last error, got " .. tostring(TC.BrowserState.lastError))
end)

test("state: an item whose row sits beyond page 5 could not check, and the tile's strip stays as it was", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    c.advance(5)
    equal(TC.BrowserState.View().tiles[1].price, "5s", "strip after the first check")
    click(tiles[1])
    local itemID = tiles[1].appearance.id * 10 + 1
    c.ah.listings = {}
    for i = 1, 6 do c.ah.listings[i] = listing("Item " .. itemID .. " filler " .. i, 1, i) end
    c.ah.listings[7] = listing("Item " .. itemID, itemID, 900)
    c.ah.pageSize = 1
    TC.BrowserState.CheckAgain()
    c.advance(60)
    local v = TC.BrowserState.View()
    equal(v.list.state, "could not check", "list state")
    equal(v.list.title, "Could not check 1 of 3 items.", "list text")
    equal(v.tiles[1].price, "5s", "strip kept")
    -- a first check cut off the same way leaves the strip empty
    c, tiles = checkState()
    itemID = tiles[1].appearance.id * 10 + 1
    for i = 1, 6 do c.ah.listings[i] = listing("Item " .. itemID .. " filler " .. i, 1, i) end
    c.ah.listings[7] = listing("Item " .. itemID, itemID, 900)
    c.ah.pageSize = 1
    click(tiles[1])
    c.advance(60)
    v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout for a first check cut off")
    equal(v.tiles[1].strip, "no answer", "strip of a first check")
end)

test("state: a listener that raises on one notification still lets the waiting check run", function()
    local c, tiles = checkState({ [1] = { 500 }, [2] = { 600 } })
    click(tiles[1])
    click(tiles[2])
    local raised = false
    TC.BrowserState.SetListener(function()
        if not raised then
            raised = true
            error("draw failed")
        end
    end)
    for _ = 1, 20 do pcall(c.advance, 1) end
    check(raised, "the listener raised")
    equal(#c.ah.sends, 6, "browses of both checks")
    local v = TC.BrowserState.View()
    equal(v.tiles[1].price, "5s", "first result kept")
    equal(v.tiles[2].price, "6s", "second result kept")
    equal(#c.errors, 1, "errors reported")
end)

test("state: a variant's name, once known, is not asked for again; an unknown one once, and once more after its event", function()
    local c, tiles = checkState({ [1] = { 500, 700 } })
    local itemID = tiles[1].appearance.id * 10 + 1
    c.ah.keyNames[itemID .. ":1"] = "Item of the Owl"
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    local v = TC.BrowserState.View()
    equal(v.list.rows[1].name, "Item of the Owl", "the variant's name")
    equal(v.list.rows[2].name, "Item " .. itemID, "the item's name while the variant's is unknown")
    local calls = c.ah.keyInfoCalls
    TC.BrowserState.View()
    TC.BrowserState.View()
    equal(c.ah.keyInfoCalls, calls, "GetItemKeyInfo calls for two Views: none, each key was asked once")
    TC.BrowserState.KeyInfoReceived(itemID)
    TC.BrowserState.View()
    equal(c.ah.keyInfoCalls, calls + 1, "the one more read after the item's event, for the unknown key")
    TC.BrowserState.View()
    TC.BrowserState.KeyInfoReceived(itemID)
    TC.BrowserState.View()
    equal(c.ah.keyInfoCalls, calls + 1, "no third read of that key")
end)

test("state: a Check again stopped by leaving the tab keeps the result, the head and Check again", function()
    local c, tiles = checkState({ [1] = { 500 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    TC.BrowserState.CheckAgain()
    c.advance(0.1)
    TC.BrowserState.Leave()
    local sends = #c.ah.sends
    local v = TC.BrowserState.View()
    local l = v.list
    equal(l.state, "found", "the kept result stays")
    equal(l.typeText, "Head, Cloth", "head type")
    equal(l.collected, false, "head: not collected")
    equal(#l.rows, 1, "its row")
    equal(l.foot.button, "Check again", "Check again")
    equal(l.foot.enabled, true, "on again")
    c.advance(20)
    TC.BrowserState.Refresh()
    TC.BrowserState.View()
    equal(#c.ah.sends, sends, "browses after coming back")
    equal(v.tiles[1].strip, "price", "strip")
end)

---------------------------------------------------------------- Browser state: scans and For sale

-- The default 370 Head appearances (1001 to 1005 collected); prices puts one
-- listing of item <id>*10+1 up per appearance id. After Refresh.
local function scanState(prices, opts)
    local c = bootState(opts)
    TC.BrowserState.Refresh()
    for id, price in pairs(prices or {}) do
        c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, price)
    end
    table.sort(c.ah.listings, function(a, b) return a.minPrice < b.minPrice end)
    return c
end
local function tileIDs(v)
    local out = {}
    for i, tile in ipairs(v.tiles) do out[i] = tile.appearance and tile.appearance.id or "placeholder" end
    return table.concat(out, ",")
end
local SAMPLE = { [1010] = 500, [1020] = 300, [1030] = 300, [1001] = 100 }

test("state: For sale on an unscanned slot starts one scan; selecting it again starts none", function()
    local c = scanState(SAMPLE)
    sweep()
    equal(#c.ah.sends, 1, "browses on selecting For sale")
    catalogue()
    sweep()
    equal(#c.ah.sends, 1, "browses on selecting For sale again while the scan runs")
    c.advance(10)
    catalogue()
    sweep()
    c.advance(10)
    equal(#c.ah.sends, 1, "browses on selecting For sale after the scan")
end)

test("state: For sale is All narrowed to not collected and for sale, cheapest first, ties by id, with the count text", function()
    local c = scanState(SAMPLE)
    c.ah.listings[#c.ah.listings + 1] = listing("Unknown", 999, 1)
    sweep()
    c.advance(10)
    local v = TC.BrowserState.View()
    -- ledger (slice B): no mode, the filters and the sort instead; equal
    -- prices keep the game's order (here the same as by id); the count
    -- says how many are for sale
    equal(v.forSaleOnly, true, "For sale only")
    equal(tileIDs(v), "1020,1030,1010", "tiles")
    equal(v.tiles[1].price, "3s", "price on the first tile")
    equal(v.count, "3 appearances, 3 for sale", "count text")
    equal(v.empty, nil, "no empty state")
end)

test("state: in For sale the Filter shows Not collected and is fixed; All gets the player's choice back", function()
    local c = scanState(SAMPLE)
    TC.BrowserState.SetFilter("all")
    sweep()
    c.advance(10)
    local v = TC.BrowserState.View()
    equal(v.filter, "Not collected", "Filter text in For sale")
    -- ledger (slice B): Show is no longer fixed with the sweep's filters:
    -- it combines with For sale only (the collected 1001 is for sale)
    equal(v.filterFixed, nil, "Filter not fixed")
    TC.BrowserState.SetFilter("collected")
    equal(TC.BrowserState.View().filter, "Collected", "Filter after a change in For sale")
    equal(tileIDs(TC.BrowserState.View()), "1001", "tiles after a change in For sale")
    catalogue()
    v = TC.BrowserState.View()
    equal(v.filter, "All", "Filter back in All")
end)

test("state: while the first scan runs, the tiles found so far are followed by placeholders to fill the page", function()
    local c = scanState({ [1010] = 500, [1020] = 300, [1030] = 700 })
    c.ah.pageSize = 2
    sweep()
    c.advance(0.26)
    local v = TC.BrowserState.View()
    equal(#v.tiles, 24, "tiles on the page")
    equal(tileIDs(v):sub(1, 21), "1020,1010,placeholder", "found tiles first, then placeholders")
    equal(v.tiles[3].strip, "bar", "a placeholder's strip")
    equal(v.tiles[1].strip, "price", "a found tile's strip")
    -- ledger (slice B): the count says how many are for sale
    equal(v.count, "2 appearances, 2 for sale", "count while scanning")
    c.advance(10)
    v = TC.BrowserState.View()
    equal(tileIDs(v), "1020,1010,1030", "tiles after the scan, no placeholder")
end)

test("state: after a scan every tile in All has a price or Not for sale, collected ones too", function()
    local c = scanState(SAMPLE)
    TC.BrowserState.SetFilter("all")
    sweep()
    c.advance(10)
    catalogue()
    local v = TC.BrowserState.View()
    for i, tile in ipairs(v.tiles) do check(tile.strip ~= nil, "tile " .. i .. " has a strip state") end
    local collectedTile = tileOf(1001)
    equal(collectedTile.collected, true, "1001 collected")
    equal(collectedTile.price, "1s", "the collected tile's price")
    equal(tileOf(1002).price, "Not for sale", "a tile the scan did not find")
    equal(v.status, "Scanned just now", "status line in All after the scan")
    -- ledger (slice B): the scan control has one label
    equal(v.statusButton, "Scan slot", "status button in All after the scan")
end)

test("state: a scan replaces the slot's earlier check results; a later check replaces that one appearance's", function()
    local c = scanState({ [1010] = 500 })
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.ClickTile(tileOf(1010).appearance)
    c.advance(10)
    equal(tileOf(1010).price, "5s", "the check's price")
    c.ah.listings[1].minPrice = 700
    sweep()
    c.advance(10)
    catalogue()
    equal(tileOf(1010).price, "7s", "the scan's price replaces the check's")
    -- a toggle change closed the flyout; opened again it shows the scan
    TC.BrowserState.ClickTile(tileOf(1010).appearance)
    equal(TC.BrowserState.View().list.foot.age, "Scanned just now", "the open list shows the scan")
    c.ah.listings[1].minPrice = 900
    TC.BrowserState.CheckAgain()
    c.advance(10)
    equal(tileOf(1010).price, "9s", "the later check replaces the scan's price")
    equal(tileOf(1002).price, "Not for sale", "the scan's result of the others stays")
end)

test("state: a click on a tile after a scan opens the list from the scan's rows and sends nothing", function()
    local c = scanState(SAMPLE)
    sweep()
    c.advance(10)
    local sends, more = #c.ah.sends, #c.ah.more
    click(TC.BrowserState.View().tiles[1])
    c.advance(5)
    equal(#c.ah.sends, sends, "browses for the click")
    equal(#c.ah.more, more, "page requests for the click")
    local l = TC.BrowserState.View().list
    equal(l.appearance.id, 1020, "the list on the clicked tile")
    equal(l.state, "found", "list state")
    equal(l.title, "1 item, cheapest first", "found title")
    equal(l.rows[1].price, "3s", "the row's price")
    equal(l.foot.age, "Scanned just now", "foot age")
    equal(l.foot.button, "Check again", "foot button")
    equal(l.typeText, "Head, Cloth", "head type")
    c.advance(4 * 60)
    equal(TC.BrowserState.View().list.foot.age, "Scanned 4 min ago", "foot age later")
end)

test("state: a click on a tile found while the first scan runs reads nothing; the list follows the scan", function()
    local c = scanState({ [1010] = 500, [1020] = 300 })
    c.ah.listings[#c.ah.listings + 1] = listing("Item 10202", 10202, 900, { itemSuffix = 2 })
    c.ah.pageSize = 2
    sweep()
    c.advance(0.26)
    click(TC.BrowserState.View().tiles[1])
    equal(#c.ah.sends, 1, "browses: the scan's only")
    equal(TC.BrowserState.View().list.title, "1 item, cheapest first", "rows known so far")
    c.advance(10)
    equal(#c.ah.sends, 1, "browses after the scan")
    equal(TC.BrowserState.View().list.title, "2 items, cheapest first", "rows after the scan")
end)

test("state: the status line in each state of 2.8, and the progress never above 95 percent before the last page", function()
    local c = scanState()
    for i = 1, 8 do c.ah.listings[i] = listing("Item " .. (10001 + i * 10), 10001 + i * 10, i * 100) end
    c.ah.pageSize = 1
    local v = TC.BrowserState.View()
    -- ledger (slice B): the scan control is "Scan slot" in every state, off
    -- while its scan runs (it was hidden then), and its sub-line says "Not
    -- scanned yet" before a scan (the catalogue's hint before)
    equal(v.status, "Not scanned yet", "All, not scanned")
    equal(v.statusButton, "Scan slot", "Scan slot, not scanned")
    equal(v.statusEnabled, true, "on, not scanned")
    sweep()
    v = TC.BrowserState.View()
    equal(v.status, "Scanning Head", "scanning")
    equal(v.statusButton, "Scan slot", "the button while scanning")
    equal(v.statusEnabled, false, "off while scanning")
    equal(v.progress, 0, "progress before the first page")
    -- every distinct progress value while the scan runs, in order
    local seen = {}
    while TC.BrowserState.View().status == "Scanning Head" do
        local p = TC.BrowserState.View().progress
        if p ~= seen[#seen] then seen[#seen + 1] = p end
        check(p <= 0.95, "progress at most 95 percent, got " .. tostring(p))
        c.advance(0.05)
    end
    equal(table.concat(seen, ","), "0,0.2,0.4,0.6,0.8,0.95", "progress by pages against an expected 5")
    c.advance(10)
    v = TC.BrowserState.View()
    equal(v.status, "Scanned just now", "scanned")
    equal(v.statusButton, "Scan slot", "button after the scan")
    equal(v.statusEnabled, true, "on after the scan")
    equal(v.progress, nil, "no progress after the scan")
    c.advance(4 * 60)
    equal(TC.BrowserState.View().status, "Scanned 4 min ago", "scanned 4 min ago")
    -- a second scan expects the first one's 8 pages
    v.statusAction()
    c.advance(0.26)
    equal(TC.BrowserState.View().progress, 1 / 8, "progress after page 1 of an expected 8")
    c.ah.silent = true
    c.advance(30)
    v = TC.BrowserState.View()
    equal(v.status, "The auction house did not answer.", "failed")
    equal(v.statusButton, "Scan slot", "button after a failure")
end)

test("state: Scan again keeps the old tiles on screen until the new scan ends", function()
    local c = scanState(SAMPLE)
    c.ah.pageSize = 1
    sweep()
    c.advance(30)
    c.ah.listings = { listing("Item 10401", 10401, 50), listing("Item 10101", 10101, 800) }
    TC.BrowserState.ScanAgain()
    c.advance(0.26)
    local v = TC.BrowserState.View()
    equal(v.status, "Scanning Head", "status while scanning again")
    equal(tileIDs(v), "1020,1030,1010", "old tiles while scanning again")
    c.advance(30)
    v = TC.BrowserState.View()
    equal(tileIDs(v), "1040,1010", "new tiles after the scan")
    equal(v.tiles[2].price, "8s", "new price")
end)

test("state: a scan that finds nothing not collected shows Nothing for sale with a button that selects All", function()
    local c = scanState({ [1001] = 100, [1002] = 100 })
    c.collectedSources[10023] = true
    TC.BrowserState.Refresh()
    sweep()
    c.advance(10)
    local v = TC.BrowserState.View()
    equal(#v.tiles, 0, "tiles")
    -- ledger (slice B): the For sale only empty state speaks of the filters
    -- shown, and its button turns For sale only off (it selected All)
    equal(v.empty.title, "Nothing for sale", "empty title")
    equal(v.empty.text, "No Head appearance shown here is on the auction house right now.", "empty text")
    equal(v.empty.button, "Show all appearances", "empty button")
    equal(v.count, "0 appearances, 0 for sale", "count")
    equal(v.status, "Scanned just now", "status")
    equal(v.statusButton, "Scan slot", "status button")
    v.empty.action()
    equal(TC.BrowserState.View().forSaleOnly, false, "For sale only after the button")
    equal(#c.ah.sends, 1, "browses")
end)

test("state: a failed scan is not kept: the failure text with Scan again, tiles found stay, For sale scans again", function()
    local c = scanState(SAMPLE)
    c.ah.pageSize = 2
    sweep()
    c.advance(0.26)
    c.ah.fail = true
    c.advance(10)
    local v = TC.BrowserState.View()
    equal(v.status, "The auction house did not answer.", "status")
    equal(v.statusButton, "Scan slot", "status button")
    equal(tileIDs(v), "1020", "the tile found before the failure stays")
    equal(v.empty, nil, "no empty state")
    catalogue()
    -- ledger (slice B): one view, one rule for a tile's price: the price a
    -- failed scan found stays on its tile with For sale only off too (the
    -- catalogue showed nothing for it); the scan is still not kept
    equal(tileOf(1020).strip, "price", "the failed scan's price in the one view")
    c.ah.fail = false
    sweep()
    equal(#c.ah.sends, 2, "For sale scans again")
    c.advance(10)
    equal(TC.BrowserState.View().status, "Scanned just now", "the new scan kept")
end)

test("state: a scan of 4 pages reads no item data; a list opened from a scan result shows the names", function()
    local c = scanState({ [1010] = 500, [1020] = 300, [1030] = 700, [1040] = 900 })
    c.ah.pageSize = 1
    local info, loads = c.itemInfoCalls, #c.loadRequests
    sweep()
    c.advance(30)
    equal(tileIDs(TC.BrowserState.View()), "1020,1010,1030,1040", "tiles after 4 pages")
    equal(c.itemInfoCalls - info, 0, "C_Item.GetItemInfo calls during the scan and the draw")
    equal(#c.loadRequests - loads, 0, "item data requests during the scan and the draw")
    click(TC.BrowserState.View().tiles[1])
    c.advance(1)
    local row = TC.BrowserState.View().list.rows[1]
    equal(row.name, "Item 10201", "the item's name on the row")
    equal(row.quality, 2, "the item's quality on the row")
end)

test("state: a Scan again that fails keeps the good result, its tiles and prices", function()
    local c = scanState(SAMPLE)
    sweep()
    c.advance(10)
    TC.BrowserState.ScanAgain()
    c.ah.fail = true
    c.advance(10)
    local v = TC.BrowserState.View()
    equal(v.status, "The auction house did not answer.", "failure text")
    equal(v.statusButton, "Scan slot", "status button")
    equal(tileIDs(v), "1020,1030,1010", "tiles stay")
    equal(v.tiles[1].price, "3s", "price stays")
    catalogue()
    equal(tileOf(1010).price, "5s", "the good scan is still kept")
end)

test("state: an appearance collected after a scan leaves For sale and sends nothing", function()
    local c = scanState(SAMPLE)
    sweep()
    c.advance(10)
    local sends, more = #c.ah.sends, #c.ah.more
    c.collectedSources[10203] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    TC.BrowserState.Refresh()
    equal(tileIDs(TC.BrowserState.View()), "1030,1010", "tiles after collecting 1020")
    c.advance(10)
    equal(#c.ah.sends, sends, "browses")
    equal(#c.ah.more, more, "page requests")
end)

-- ledger (slice B): coming back scans again with Scan when shown on (it
-- did in For sale), and starts nothing with it off (as in All)
test("state: leaving the tab during a scan cancels it; coming back with Scan when shown scans once", function()
    local c = scanState(SAMPLE)
    c.ah.pageSize = 1
    TC.BrowserState.SetScanWhenShown(true)
    sweep()
    c.advance(0.26)
    TC.BrowserState.Leave()
    local sends, more = #c.ah.sends, #c.ah.more
    c.advance(30)
    equal(#c.ah.sends + #c.ah.more, sends + more, "messages after leaving")
    local v = TC.BrowserState.View()
    equal(v.forSaleOnly, true, "the view as it was")
    TC.BrowserState.Enter()
    equal(#c.ah.sends, sends + 1, "a new scan on coming back")
    TC.BrowserState.Enter()
    equal(#c.ah.sends, sends + 1, "no second scan on entering again")
    c.advance(30)
    equal(tileIDs(TC.BrowserState.View()), "1020,1030,1010", "tiles after the new scan")
    -- with Scan when shown off, coming back starts nothing
    catalogue()
    TC.BrowserState.SetScanWhenShown(false)
    TC.BrowserState.ScanAgain()
    TC.BrowserState.Leave()
    sends = #c.ah.sends
    TC.BrowserState.Enter()
    equal(#c.ah.sends, sends, "no scan on coming back in All")
end)

test("state: closing the auction window discards the scan result and the mode", function()
    local c = scanState(SAMPLE)
    sweep()
    c.advance(10)
    TC.BrowserState.Reset()
    TC.BrowserState.Refresh()
    local v = TC.BrowserState.View()
    -- ledger (slice B): For sale only and the sort are kept between visits
    -- (the mode was not); the scan result is discarded: no tile, the
    -- not-scanned empty state
    equal(v.forSaleOnly, true, "For sale only kept")
    equal(v.status, "Not scanned yet", "status")
    equal(v.empty and v.empty.title, "Not scanned yet", "the empty state says to scan")
    catalogue()
    for _, tile in ipairs(TC.BrowserState.View().tiles) do equal(tile.strip, nil, "strip after closing") end
    sweep()
    equal(#c.ah.sends, 2, "For sale scans again in the new visit")
    -- closing during a scan: late answers change nothing
    TC.BrowserState.Reset()
    c.advance(10)
    TC.BrowserState.Refresh()
    equal(TC.BrowserState.View().status, "Not scanned yet", "status after a late answer")
end)

---------------------------------------------------------------- Follow-ups of step 3

test("follow-up 1: an error inside a check's answer handler ends it as could not check, reported once, and the next check runs", function()
    local c, tiles = checkState({ [2] = { 600 } })
    local itemID = tiles[1].appearance.id * 10 + 1
    -- the second row's item level is not a number: formatting its key raises in the loop over rows
    c.ah.listings[#c.ah.listings + 1] = listing("Item " .. itemID, itemID, 100)
    c.ah.listings[#c.ah.listings + 1] = listing("Item " .. itemID, itemID, 100, { itemLevel = "broken" })
    click(tiles[1])
    local ok, err = pcall(c.advance, 30)
    check(ok, "no error out of the client: " .. tostring(err))
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout for the broken check")
    equal(v.tiles[1].strip, "no answer", "its strip")
    equal(#c.errors, 1, "errors reported")
    check(c.errors[1]:find("number expected", 1, true), "the error reported, got " .. tostring(c.errors[1]))
    -- a check waiting behind a broken one
    c.errors = {}
    click(tiles[1])
    click(tiles[2])
    ok, err = pcall(c.advance, 30)
    check(ok, "no error out of the client: " .. tostring(err))
    equal(#c.errors, 1, "errors reported for the second broken check")
    equal(TC.BrowserState.View().tiles[2].price, "6s", "the check behind it ran")
end)

test("follow-up 2: a check stopped by leaving the tab before its items loaded keeps nothing and sends nothing", function()
    local c, tiles = checkState(nil, { items = { [10061] = { name = "A", quality = 2, bindType = 2, subType = "Cloth", load = 1 },
        [10062] = { name = "B", quality = 2, bindType = 2, subType = "Cloth", load = 1 },
        [10063] = { name = "C", quality = 2, bindType = 2, subType = "Cloth", load = 1 } } })
    check(tiles[1].appearance.id == 1006, "fixture: tile 1 is appearance 1006")
    click(tiles[1])
    c.advance(0.1)
    TC.BrowserState.Leave()
    c.advance(3)
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout")
    equal(v.tiles[1].strip, nil, "the stopped check kept nothing")
    equal(#c.ah.sends, 0, "browses")
end)

test("follow-up 3: cannot be sold only when an item is known and every item binds; no item known could not check", function()
    -- no source at all
    local c = checkClient({})
    local r = runCheck(c)
    equal(r.result.outcome, "could not check", "an appearance without sources")
    equal(#c.ah.sends, 0, "browses without sources")
    -- GetSourceInfo answers nothing
    c = checkClient({ { 501, "Willow Boots", BOE } }, nil, { sourceInfoNil = true })
    r = runCheck(c)
    equal(r.result.outcome, "could not check", "GetSourceInfo answering nothing")
    -- items that fail to load are not on this server (TC-32)
    c = checkClient({ { 501, "Bound Boots", BOP, "fail" } })
    equal(runCheck(c).result.outcome, "cannot be sold", "an item that failed to load")
    -- every item known to bind
    c = checkClient({ { 502, "Bound Boots", BOP }, { 503, "Quest Boots", QUEST } })
    equal(runCheck(c).result.outcome, "cannot be sold", "every item binds")
    -- in the item list
    local s = bootState({ appearances = { { id = 1, uiOrder = 1, sources = {}, classes = { [9] = true } } } })
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    click(TC.BrowserState.View().tiles[1])
    s.advance(5)
    local v = TC.BrowserState.View()
    equal(v.list, nil, "no flyout")
    equal(v.tiles[1].strip, "no answer", "strip")
end)

test("follow-up 4: the head's type comes from any item of the appearance, also one that cannot be traded", function()
    local c = bootState({ appearances = { { id = 1, uiOrder = 1, sources = { 11, 12 }, classes = { [9] = true } } },
        items = { [11] = { name = "Bound Boots", quality = 2, bindType = 1, subType = "Leather" },
            [12] = { name = "Plain Boots", quality = 2, bindType = 2 } } })
    TC.BrowserState.Refresh()
    click(TC.BrowserState.View().tiles[1])
    c.advance(5)
    click(TC.BrowserState.View().tiles[1])
    local l = TC.BrowserState.View().list
    equal(l.typeText, "Head, Leather", "head type")
end)

---------------------------------------------------------------- Whole addon

local function find(c, pred)
    for _, w in ipairs(c.widgets) do
        if pred(w) then return w end
    end
end
local function findAll(c, pred)
    local out = {}
    for _, w in ipairs(c.widgets) do
        if pred(w) then out[#out + 1] = w end
    end
    return out
end
-- Shown, and every parent shown.
local function visible(w)
    while w do
        if not w.shown then return false end
        w = w.parent
    end
    return true
end
local function textShown(c, text)
    return find(c, function(w) return w.text == text and visible(w) end) ~= nil
end
-- A selector (class, weapon type, Filter) of that width: Blizzard's
-- dropdown or the panel's own button. A dropdown that was made and hidden
-- before it got a place (a half-made one the panel gave up on) is not one.
local function selector(c, width)
    return find(c, function(w)
        if w.kind == "DropdownButton" and #w.points == 0 then return false end
        return (w.kind == "DropdownButton" or w.kind == "Button") and w.width == width
    end)
end
-- Opens a selector's menu as a press does; answers its entries' texts in
-- order ("-" for the line Blizzard's menu draws) and a function choosing an
-- entry by its text.
local function openMenu(c, button)
    local texts = {}
    if button.kind == "DropdownButton" then
        button.scripts.OnMouseDown(button, "LeftButton")
        for i, e in ipairs(c.menuEntries()) do texts[i] = e == "-" and "-" or e.text end
        return texts, c.choose
    end
    button.scripts.OnClick(button)
    local entries = findAll(c, function(w) return w.kind == "Button" and w.parent == button.menu and visible(w) end)
    for i, e in ipairs(entries) do texts[i] = e.text end
    return texts, function(text)
        for _, e in ipairs(entries) do
            if e.text == text then e.scripts.OnClick(e) return true end
        end
        return false
    end
end

-- Loads every file, logs in, and opens the auction house twice. Returns the
-- tab button.
local function login(opts)
    local c = boot(opts)
    -- opts.beforeLoaded: run after the files load, before ADDON_LOADED (a test language registers there)
    if opts and opts.beforeLoaded then opts.beforeLoaded() end
    c.fire("ADDON_LOADED", "TransmogChecker")
    c.fire("PLAYER_LOGIN")
    return c
end
local function tabsOf(c)
    return findAll(c, function(w) return w.name and w.name:find("^LibAHFrame%-1%.0%-") end)
end
local function visitTwice(opts)
    local c = login(opts)
    c.openAuction()
    c.closeAuction()
    c.openAuction()
    return c, tabsOf(c)
end
-- Under w, at any depth.
local function under(w, root)
    w = w.parent
    while w do
        if w == root then return true end
        w = w.parent
    end
    return false
end
local function setUnitCalls(c)
    local n = 0
    for _, w in ipairs(c.widgets) do n = n + (w.callCount.SetUnit or 0) end
    return n
end
-- Blizzard's Buy tab: the window goes back to its own display mode.
local function selectBuy()
    AuctionHouseFrame:SetDisplayMode({ "BuyTab" })
end
-- The funnel: Blizzard's filter dropdown, or the panel's own 30 square
-- button with its own menu.
local function funnelOf(c)
    return find(c, function(w)
        if w.kind == "DropdownButton" then return w.template == "WowStyle1FilterDropdownTemplate" and #w.points > 0 end
        return w.kind == "Button" and w.width == 30 and w.height == 30 and w.menu ~= nil
    end)
end
-- The Show entry the funnel's menu marks, read by opening it and closing it.
local function markedShow(c)
    local funnel = funnelOf(c)
    openMenu(c, funnel)
    local marked
    for _, e in ipairs(c.menuEntries()) do
        if e ~= "-" and e.selected and not marked then marked = e.text end
    end
    funnel:CloseMenu()
    return marked
end
local function countShown(c)
    return find(c, function(w) return w.kind == "FontString" and w.text and w.text:find("^%d+ .*appearance") and visible(w) end)
end

test("opening the auction window creates the tab and the bare panel, and builds and dresses nothing", function()
    local c = login()
    local before = #c.widgets
    c.loadAuctionUI()
    local blizzard = #c.widgets - before
    c.openAuction()
    local tab = tabsOf(c)[1]
    local panel = tab.frameRef
    -- the library's root frame and tab button, and the panel
    equal(#c.widgets - before - blizzard, 3, "widgets made on the first AUCTION_HOUSE_SHOW")
    equal(#findAll(c, function(w) return under(w, panel) end), 0, "widgets inside the panel")
    equal(setUnitCalls(c), 0, "SetUnit calls")
    c.closeAuction()
    c.openAuction()
    equal(#findAll(c, function(w) return under(w, panel) end), 0, "widgets inside the panel after a second visit")
    equal(setUnitCalls(c), 0, "SetUnit calls after a second visit")
    equal(c.listCalls, 0, "list reads")
end)

test("selecting the tab builds the browser once", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local built = #c.widgets
    equal(#findAll(c, function(w) return w.kind == "DressUpModel" end), 24, "models")
    equal(setUnitCalls(c), 24, "SetUnit calls")
    selectBuy()
    tabs[1].scripts.OnClick(tabs[1])
    c.closeAuction()
    c.openAuction()
    tabs[1].scripts.OnClick(tabs[1])
    equal(#c.widgets, built, "widgets after leaving, re-entering and a new visit")
    equal(setUnitCalls(c), 24, "SetUnit calls after re-entering")
end)

test("closing with the tab selected and opening again reads and dresses nothing until the tab is selected", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local reads, dressed, units = c.listCalls, #c.tryOn, setUnitCalls(c)
    c.closeAuction()
    c.openAuction()
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    equal(c.listCalls, reads, "list reads after reopening")
    equal(#c.tryOn, dressed, "models dressed after reopening")
    equal(setUnitCalls(c), units, "SetUnit calls after reopening")
    check(not tabs[1].frameRef:IsShown(), "the panel hidden after reopening")
    tabs[1].scripts.OnClick(tabs[1])
    equal(c.listCalls, reads + 1, "list reads after selecting the tab again")
end)

test("login and two auction house visits make one tab and no C_AuctionHouse call", function()
    local c, tabs = visitTwice()
    equal(#tabs, 1, "tabs created")
    equal(tabs[1].text, "Appearances", "tab text")
    equal(#c.auctionTouches, 0, "C_AuctionHouse accesses (" .. table.concat(c.auctionTouches, ", ") .. ")")
    equal(c.listCalls, 0, "appearance list reads before the tab is selected")
end)

test("selecting the tab asks the state for one page and draws it", function()
    local c, tabs = visitTwice()
    local views, realView = 0, TC.BrowserState.View
    TC.BrowserState.View = function() views = views + 1; return realView() end
    tabs[1].scripts.OnClick(tabs[1])
    equal(views, 1, "View calls on selecting the tab")
    equal(AuctionHouseFrame.title, "Appearance Browser", "window title")
    equal(#c.tryOn, 24, "models dressed")
    equal(#c.cameras, 24, "cameras applied")
    -- ledger (slice B): the scan control's one label and its sub-line
    for _, text in ipairs({ "365 appearances", "Scan slot", "Page 1 / 16", "Not scanned yet" }) do
        check(textShown(c, text), "the text \"" .. text .. "\" on screen")
    end
    equal(#c.auctionTouches, 0, "C_AuctionHouse accesses")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("the panel forwards the wheel, the arrows and the Filter menu to the state", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local wheel = find(c, function(w) return w.scripts.OnMouseWheel end)
    wheel.scripts.OnMouseWheel(wheel, -1)
    check(textShown(c, "Page 2 / 16"), "page 2 after the wheel turned down")
    wheel.scripts.OnMouseWheel(wheel, 1)
    check(textShown(c, "Page 1 / 16"), "page 1 after the wheel turned up")
    local _, choose = openMenu(c, funnelOf(c))
    check(choose("Collected"), "a \"Collected\" entry in the funnel's menu")
    check(textShown(c, "5 appearances"), "count after choosing Collected")
    equal(markedShow(c), "Collected", "the funnel marks Collected")
    local arrows = findAll(c, function(w) return w.kind == "Button" and visible(w) and w.width == 22 and w.calls.SetNormalTexture end)
    equal(#arrows, 0, "paging arrows shown with one page")
end)

-- ledger (slice B): Show is kept between visits now (saved); the class goes
-- back to the character's own, the list is read again
test("closing the auction house starts the next visit fresh, Show as chosen", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.SelectClass(8)
    c.closeAuction()
    c.openAuction()
    tabs[1].scripts.OnClick(tabs[1])
    equal(markedShow(c), "All", "Show kept on All")
    equal(TC.BrowserState.View().classes.text, "Warlock", "the class back on the character's own")
    equal(c.listCalls, 2, "list read again in the new visit")
end)

-- Nothing on screen that claims the slot has no appearance.
local function unavailableOnScreen(c, what)
    equal(countShown(c), nil, what .. ": count text shown")
    check(not textShown(c, "No matches"), what .. ": no empty-state title")
    check(not find(c, function(w) return w.text and w.text:find("^Page ") and visible(w) end), what .. ": no page text")
    equal(#findAll(c, function(w) return w.kind == "DressUpModel" and visible(w) end), 0, what .. ": tiles shown")
    local head = find(c, function(w) return w.slot == "head" and w.ring end)
    check(head and visible(head.ring), what .. ": Head chosen in the slot row")
end

test("a missing collections API leaves the panel without tiles or empty-slot text and raises no error", function()
    local c, tabs = visitTwice({ noTransmog = true })
    local ok, err = pcall(tabs[1].scripts.OnClick, tabs[1])
    check(ok, "no error: " .. tostring(err))
    equal(#c.tryOn, 0, "models dressed")
    unavailableOnScreen(c, "missing API")
    equal(#c.auctionTouches, 0, "C_AuctionHouse accesses")
end)

test("a failing list call raises nothing to the player, and a later read fills the grid", function()
    local c, tabs = visitTwice({ listRaises = 1 })
    local ok, err = pcall(tabs[1].scripts.OnClick, tabs[1])
    check(ok, "no error: " .. tostring(err))
    unavailableOnScreen(c, "failed read")
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    equal(#c.tryOn, 24, "models dressed after a later read")
    check(textShown(c, "365 appearances"), "count after a later read")
end)

test("an empty first read does not stick: the collection event and re-entering the tab read again", function()
    local c, tabs = visitTwice({ listEmpty = 1 })
    tabs[1].scripts.OnClick(tabs[1])
    unavailableOnScreen(c, "empty read")
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    check(textShown(c, "365 appearances"), "count after the collection event")

    c, tabs = visitTwice({ listEmpty = 1 })
    tabs[1].scripts.OnClick(tabs[1])
    unavailableOnScreen(c, "empty read")
    selectBuy()
    tabs[1].scripts.OnClick(tabs[1])
    check(textShown(c, "365 appearances"), "count after re-entering the tab")
end)

test("the class filter writes of the weapon type pass firing the collection event give one read and one draw", function()
    local apps = Fake.appearances(370, 5)
    for _, a in ipairs(Fake.appearances(10, 0, Fake.CATEGORIES.Dagger, 3000)) do apps[#apps + 1] = a end
    local c, tabs = visitTwice({ classFilter = 8, setClassFires = true, appearances = apps })
    local ok, err = pcall(tabs[1].scripts.OnClick, tabs[1])
    check(ok, "no error: " .. tostring(err))
    equal(c.setClassCalls, nil, "no class filter write when the tab opens")
    local views, realView = 0, TC.BrowserState.View
    TC.BrowserState.View = function() views = views + 1; return realView() end
    local reads = c.listCalls
    ok, err = pcall(TC.BrowserState.SelectSlot, "mainhand")
    c.advance(1)
    TC.BrowserState.View = realView
    check(ok, "no error: " .. tostring(err))
    equal(c.setClassCalls, 10, "class filter set for nine classes and restored")
    equal(c.listCalls - reads, 10, "list reads: the ten main hand types once")
    equal(views, 2, "draws: the slot opened empty, the pass ended")
    equal(c.collections.classFilter, 8, "class filter after the weapon slot")
end)

test("the empty-state button forwards its action through the panel", function()
    local c, tabs = visitTwice({ appearances = Fake.appearances(30, 0) })
    tabs[1].scripts.OnClick(tabs[1])
    TC.BrowserState.SetFilter("collected")
    check(textShown(c, "No collected Head appearances for Warlock."), "the empty-state text")
    local button = find(c, function(w) return w.kind == "Button" and w.text == "Show all" and visible(w) end)
    check(button, "a shown \"Show all\" button")
    button.scripts.OnClick(button)
    equal(markedShow(c), "All", "Show All after the button")
    check(textShown(c, "30 appearances"), "count after the button")
    check(not textShown(c, "Show all"), "the button gone")
end)

test("the panel draws the arrows' state from the view", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local arrows = findAll(c, function(w) return w.kind == "Button" and w.width == 22 and visible(w) and w.calls.SetNormalTexture end)
    equal(#arrows, 2, "arrows shown")
    local v = TC.BrowserState.View()
    equal(arrows[1].enabled, v.previousEnabled, "previous arrow")
    equal(arrows[2].enabled, v.nextEnabled, "next arrow")
    equal(arrows[1].enabled, false, "previous on page 1")
end)

test("the collection event refreshes collected while the panel is shown and not while it is hidden", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    c.collectedSources[1370 * 10 + 1] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    check(textShown(c, "364 appearances"), "count after the event while shown")
    selectBuy()
    local views, realView = 0, TC.BrowserState.View
    TC.BrowserState.View = function() views = views + 1; return realView() end
    c.collectedSources[1369 * 10 + 1] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    equal(views, 0, "draws while hidden")
    tabs[1].scripts.OnClick(tabs[1])
    check(textShown(c, "363 appearances"), "count on coming back")
end)

test("buttons without Blizzard's template get a font object, or none when it is missing", function()
    for _, opts in ipairs({ { noButtonTemplate = true }, { noButtonTemplate = true, noFontObjects = true } }) do
        local c, tabs = visitTwice(opts)
        local ok, err = pcall(tabs[1].scripts.OnClick, tabs[1])
        check(ok, "no error: " .. tostring(err))
        equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
        check(funnelOf(c) and visible(funnelOf(c)), "the funnel")
    end
end)

---------------------------------------------------------------- Whole addon: checks

test("whole: login, the auction window, the tab, paging and the Filter send nothing to the auction house", function()
    local c, tabs = visitTwice()
    c.ah.listings = { listing("Item 10061", 10061, 500) }
    tabs[1].scripts.OnClick(tabs[1])
    local wheel = find(c, function(w) return w.scripts.OnMouseWheel and w.kind == "Frame" end)
    wheel.scripts.OnMouseWheel(wheel, -1)
    wheel.scripts.OnMouseWheel(wheel, 1)
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.SetFilter("collected")
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    selectBuy()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(120)
    equal(#c.ah.sends, 0, "browses")
    equal(#c.ah.more, 0, "requests for more")
    equal(#c.auctionTouches, 0, "C_AuctionHouse accesses (" .. table.concat(c.auctionTouches, ", ") .. ")")
end)

-- The tile frames of the grid, in order.
local function tileFrames(c)
    return findAll(c, function(w) return w.model and w.button end)
end

test("whole: a click on a tile whose appearance has two tradeable names makes exactly two browses", function()
    local c, tabs = visitTwice({
        appearances = { { id = 1, uiOrder = 1, sources = { 11, 12, 13 }, classes = { [9] = true } },
            { id = 2, uiOrder = 2, sources = { 21 }, classes = { [9] = true } } },
        sourceItems = { [11] = 501, [12] = 502, [13] = 503, [21] = 601 },
        items = { [501] = { name = "Willow Boots", quality = 2, bindType = 2, subType = "Cloth" },
            [502] = { name = "Ivy Boots", quality = 3, bindType = 0, subType = "Cloth" },
            [503] = { name = "Bound Boots", quality = 4, bindType = 1, subType = "Cloth" } },
    })
    c.ah.listings = { listing("Willow Boots", 501, 4876312, { totalQuantity = 2 }), listing("Ivy Boots", 502, 990000) }
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    -- Collections' order: uiOrder descending
    frames[2].button.scripts.OnClick(frames[2].button)
    check(not textShown(c, "Checking the auction house"), "no flyout while it checks")
    c.advance(10)
    equal(#c.ah.sends, 2, "browses")
    frames[2].button.scripts.OnClick(frames[2].button)
    check(textShown(c, "Head, Cloth"), "head type on screen")
    check(textShown(c, "2 items, cheapest first"), "found title on screen")
    check(textShown(c, "Willow Boots"), "a found row's name")
    check(textShown(c, "x2"), "a found row's quantity")
    check(textShown(c, "Checked just now"), "the foot's age")
    check(textShown(c, "Check again"), "the foot's button")
    check(visible(frames[2].openGlow), "the open glow (Collections' selected border)")
    -- the strip shows the cheapest, 99g, with coin icons
    check(frames[2].price.text:find("^99"), "strip price drawn, got " .. tostring(frames[2].price.text))
    -- the found row's name follows the variant's own name once it arrives
    c.ah.keyNames["501:0"] = "Willow Boots of the Owl"
    c.fire("ITEM_KEY_ITEM_INFO_RECEIVED", 501)
    -- the panel redraws for item key info once per frame (TC-32)
    c.frame()
    check(textShown(c, "Willow Boots of the Owl"), "the variant's name")
    -- the close mark closes the flyout
    local close = find(c, function(w) return w.kind == "Button" and w.width == 20 and w.height == 20 and visible(w) end)
    close.scripts.OnClick(close)
    check(not textShown(c, "Check again"), "the list closed")
    equal(#c.ah.sends, 2, "browses after closing")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
    equal(#c.forbidden, 0, "forbidden calls: " .. table.concat(c.forbidden, ", "))
end)

test("whole: leaving the tab during a check sends nothing more", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    frames[1].button.scripts.OnClick(frames[1].button)
    c.advance(0.1)
    selectBuy()
    tabs[1].frameRef:Hide()
    local sends = #c.ah.sends
    c.advance(30)
    equal(#c.ah.sends, sends, "browses after leaving")
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    equal(#c.ah.sends, sends, "browses after coming back")
end)

test("whole: the collection event during a check and with the list open ends the check normally and sends nothing twice", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local id = frames[1].appearance.id
    c.ah.listings = { listing("Item " .. (id * 10 + 1), id * 10 + 1, 500) }
    frames[1].button.scripts.OnClick(frames[1].button)
    c.advance(0.1)
    -- another appearance becomes collected while the check runs
    c.collectedSources[frames[10].appearance.id * 10 + 1] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    c.advance(10)
    equal(#c.ah.sends, 3, "browses: one per item name")
    frames[1].button.scripts.OnClick(frames[1].button)
    check(textShown(c, "1 item, cheapest first"), "the check ended as found")
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    c.advance(10)
    check(textShown(c, "Check again"), "the list still open after an event that changes nothing")
    equal(#c.ah.sends, 3, "browses after the event with the list open")
    -- the open appearance itself becomes collected: Not collected removes it
    c.collectedSources[id * 10 + 1] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    check(not textShown(c, "Check again"), "the list closed when the Filter removed its appearance")
    c.advance(10)
    equal(#c.ah.sends, 3, "browses after the list closed")
end)

-- One appearance with one item, Willow Boots (501), listed at 5s.
local function oneItemWhole()
    local c, tabs = visitTwice({ appearances = { { id = 1, uiOrder = 1, sources = { 11 }, classes = { [9] = true } } },
        sourceItems = { [11] = 501 },
        items = { [501] = { name = "Willow Boots", quality = 2, bindType = 2, subType = "Cloth" } } })
    c.ah.listings = { listing("Willow Boots", 501, 500) }
    tabs[1].scripts.OnClick(tabs[1])
    return c, tileFrames(c)
end

test("whole: a found row's name follows the variant's name the client sends by itself", function()
    local c, frames = oneItemWhole()
    c.ah.keyNames["501:0"] = "Willow Boots of the Owl"
    frames[1].button.scripts.OnClick(frames[1].button)
    c.advance(0.26)
    frames[1].button.scripts.OnClick(frames[1].button)
    check(textShown(c, "1 item, cheapest first"), "found")
    check(textShown(c, "Willow Boots"), "the item's name before the variant's arrives")
    -- the event at 0.012 s; the panel redraws on the next frame (TC-32)
    c.advance(0.012 + c.FRAME)
    check(textShown(c, "Willow Boots of the Owl"), "the variant's name after the client's own event")
end)

-- The flyout frame, 232 wide (layout B), and its widgets.
local function itemListFrame(c)
    return find(c, function(w) return w.kind == "Frame" and w.width == 232 end)
end
-- The same two clicks on a tile's frame; answers the flyout.
local function openTile(c, frame)
    c.click(frame.button)
    c.advance(10)
    c.click(frame.button)
    return itemListFrame(c)
end

test("whole: the head's Collected line has the check and is green; a look not collected has neither", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    TC.BrowserState.SetFilter("collected")
    local frames = tileFrames(c)
    frames[1].button.scripts.OnClick(frames[1].button)
    c.advance(10)
    frames[1].button.scripts.OnClick(frames[1].button)
    local list = itemListFrame(c)
    local collected = find(c, function(w) return w.text == "Collected" and w.kind == "FontString" and under(w, list) end)
    check(collected and visible(collected), "the Collected line")
    equal(collected.textColor[2], 1, "Collected in green (GREEN_FONT_COLOR)")
    local tileCheck = frames[1].check.calls.SetTexture[1]
    local icon = find(c, function(w)
        return w.kind == "Texture" and under(w, list) and w.calls.SetTexture and w.calls.SetTexture[1] == tileCheck
    end)
    check(icon and visible(icon), "the check beside Collected, the tile's check texture")
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.CloseList()
    local notCollected
    for _, f in ipairs(frames) do
        if f.appearance and not TC.Appearances.IsCollected(f.appearance) then notCollected = f break end
    end
    notCollected.button.scripts.OnClick(notCollected.button)
    c.advance(10)
    notCollected.button.scripts.OnClick(notCollected.button)
    check(not visible(collected), "no Collected line")
    check(not visible(icon), "no check")
end)

test("whole: while the flyout is open the wheel over it scrolls its four rows; the grid never moves", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local itemID = frames[1].appearance.id * 10 + 1
    for n = 1, 9 do
        c.ah.listings[n] = listing("Item " .. itemID, itemID, n * 100, { itemSuffix = n })
    end
    local grid = frames[1]:GetParent()
    equal(grid.width, 736, "grid width with 8 columns")
    frames[1].button.scripts.OnClick(frames[1].button)
    c.advance(10)
    frames[1].button.scripts.OnClick(frames[1].button)
    local list = itemListFrame(c)
    equal(grid.width, 736, "grid width with the flyout open")
    local function inList(text)
        return find(c, function(w) return w.text == text and under(w, list) and visible(w) end) ~= nil
    end
    check(inList("1s") and inList("4s") and not inList("5s"), "rows 1 to 4 shown")
    local page = TC.BrowserState.View().page
    list.scripts.OnMouseWheel(list, -1)
    check(not inList("1s") and inList("5s"), "the rows scrolled by one")
    equal(TC.BrowserState.View().page, page, "the grid's page")
    TC.BrowserState.CloseList()
    equal(grid.width, 736, "grid width after closing")
end)

---------------------------------------------------------------- Whole addon: scans

-- Chooses the funnel's entry of that text, as a click does, and closes a
-- menu a checkbox left open; answers whether the entry was there.
local function funnelPick(c, text)
    local funnel = funnelOf(c)
    local _, choose = openMenu(c, funnel)
    local ok = choose(text)
    if funnel.kind == "DropdownButton" and funnel:IsMenuOpen() then funnel:CloseMenu() end
    return ok
end
-- The scan control, shown.
local function scanControl(c)
    return find(c, function(w) return w.kind == "Button" and w.text == "Scan slot" and visible(w) end)
end
-- ledger (slice B): the catalogue and sweep toggles became the funnel's
-- choices: the sweep is Show Not collected, For sale only and Price: low to
-- high, and its scan the scan control's click when the slot had no kept
-- scan; the catalogue is For sale only off and the Default sort.
local function panelSweep(c)
    funnelPick(c, "Not collected")
    if not TC.BrowserState.View().forSaleOnly then funnelPick(c, "For sale only") end
    funnelPick(c, "Price: low to high")
    local status = TC.BrowserState.View().status
    if not (status:find("^Scanned") or status:find("^Scanning")) then
        local control = scanControl(c)
        control.scripts.OnClick(control)
    end
end
local function panelCatalogue(c)
    if TC.BrowserState.View().forSaleOnly then funnelPick(c, "For sale only") end
    funnelPick(c, "Collections order")
end

test("whole: the files in .toc order, login, the window, the tab, paging, the Filter and All send nothing", function()
    local c, tabs = visitTwice()
    local order = table.concat(c.loaded, "|")
    check(order:find("TC_Check.lua|TC/Browser/TC_Scan.lua|TC/Browser/TC_BrowserState.lua", 1, true),
        "TC_Scan.lua loads after TC_Check.lua and before the state, got " .. order)
    for id = 1010, 1030, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    local wheel = find(c, function(w) return w.scripts.OnMouseWheel and w.kind == "Frame" end)
    wheel.scripts.OnMouseWheel(wheel, -1)
    wheel.scripts.OnMouseWheel(wheel, 1)
    TC.BrowserState.SetFilter("all")
    panelCatalogue(c)
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    selectBuy()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(120)
    equal(#c.ah.sends, 0, "browses")
    equal(#c.ah.more, 0, "requests for more")
    equal(#c.auctionTouches, 0, "C_AuctionHouse accesses (" .. table.concat(c.auctionTouches, ", ") .. ")")
end)

test("whole: selecting For sale makes one browse and a page request per further page, and draws the scan", function()
    local c, tabs = visitTwice()
    c.ah.pageSize = 2
    for id = 1010, 1050, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    panelSweep(c)
    c.advance(0.26)
    check(textShown(c, "Scanning Head"), "the status line while scanning")
    local bars = findAll(c, function(w) return w.kind == "Texture" and w.width == 30 and w.height == 4 and visible(w) end)
    equal(#bars, 22, "placeholder bars after the first page")
    c.advance(30)
    equal(#c.ah.sends, 1, "browses")
    equal(#c.ah.more, 2, "requests for more: 3 pages")
    check(textShown(c, "Scanned just now"), "the status line after the scan")
    -- ledger (slice B): the scan control's one label; the count says how
    -- many are for sale; Show is not fixed and For sale only is ticked
    check(scanControl(c), "the Scan slot button")
    check(textShown(c, "5 appearances, 5 for sale"), "count text")
    openMenu(c, funnelOf(c))
    local show, box = c.menuEntries()[3], c.menuEntries()[5]
    equal(show.text .. tostring(show.selected) .. tostring(show.enabled), "Not collectedtruetrue", "Show on Not collected")
    equal(box.text .. tostring(box.selected), "For sale onlytrue", "For sale only ticked")
    funnelOf(c):CloseMenu()
    equal(#findAll(c, function(w) return w.model and w.button and visible(w) end), 5, "tiles shown")
    -- ledger (slice B): the sweep view's rescan on coming back is Scan when
    -- shown's, ticked here
    funnelPick(c, "Scan prices when the tab opens")
    equal(TC.BrowserState.View().scanWhenShown, true, "Scan when shown on")
    -- leaving the tab and coming back after a finished scan reads nothing
    selectBuy()
    tabs[1].frameRef:Hide()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    equal(#c.ah.sends, 1, "browses after coming back")
    -- Scan again through the panel
    local again = scanControl(c)
    again.scripts.OnClick(again)
    c.advance(0.1)
    -- leaving during it and coming back scans once
    selectBuy()
    tabs[1].frameRef:Hide()
    c.advance(30)
    equal(#c.ah.sends, 2, "browses after leaving during Scan again")
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    equal(#c.ah.sends, 3, "browses after coming back")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
    equal(#c.forbidden, 0, "forbidden calls: " .. table.concat(c.forbidden, ", "))
end)

---------------------------------------------------------------- All 14 slots (step 5)

local CAT = Fake.CATEGORIES
local SLOT_KEYS = { "head", "shoulder", "back", "chest", "shirt", "tabard", "wrist", "hands", "waist", "legs", "feet",
    "mainhand", "offhand", "ranged" }

-- Head (370, 5 collected, ids 1001+), legs (30, ids 2001+), daggers (10,
-- ids 3001+), one-handed swords (8, ids 4001+), bows (5, ids 5001+) and
-- shields (4, ids 6001+).
local function manySlots()
    local list = Fake.appearances(370, 5)
    local function add(more) for _, a in ipairs(more) do list[#list + 1] = a end end
    add(Fake.appearances(30, 0, CAT.Legs, 2000))
    add(Fake.appearances(10, 0, CAT.Dagger, 3000))
    add(Fake.appearances(8, 0, CAT.OneHSword, 4000))
    add(Fake.appearances(5, 0, CAT.Bow, 5000))
    add(Fake.appearances(4, 0, CAT.Shield, 6000))
    return list
end

local function listedText(c)
    local out = {}
    for i, l in ipairs(c.listed) do out[i] = l.category .. "@" .. tostring(l.slotID) end
    return table.concat(out, ",")
end

test("slots: each of the 14 slots reads the categories and the inventory slot of spec 4.3", function()
    -- spec 4.3, the categories by their numbers and the inventory slots
    local expected = { head = "1@1", shoulder = "2@3", back = "3@15", chest = "4@5", shirt = "5@4", tabard = "6@19",
        wrist = "7@9", hands = "8@10", waist = "9@6", legs = "10@7", feet = "11@8",
        mainhand = "13@16,14@16,15@16,16@16,17@16,20@16,21@16,22@16,23@16,24@16",
        offhand = "18@17,19@17", ranged = "12@18,25@18,26@18,27@18" }
    for _, opts in ipairs({ {}, { noCategoryInfo = true } }) do
        for _, key in ipairs(SLOT_KEYS) do
            local c = boot(opts)
            TC.Appearances.List(key)
            equal(listedText(c), expected[key], key .. " read with " .. (next(opts) or "category info"))
        end
    end
    equal(#TC.Slots, 14, "slots in the row")
    local names = {}
    for i, s in ipairs(TC.Slots) do names[i] = TC.L[s.nameKey] .. ":" .. s.group end
    equal(table.concat(names, ","), "Head:1,Shoulder:1,Back:1,Chest:1,Shirt:1,Tabard:1,Wrist:1,Hands:2,Waist:2,"
        .. "Legs:2,Feet:2,Main hand:3,Off hand:3,Ranged:3", "the row's order and groups")
end)

test("slots: a weapon slot is the union of its categories without duplicates; a weapon type narrows to one", function()
    local list = manySlots()
    -- appearance 3001 is listed under one-handed swords too
    list[#list + 1] = { id = 3001, uiOrder = 9, minIlvl = 0, sources = { 30011 }, category = CAT.OneHSword, classes = { [9] = true } }
    local c = boot({ appearances = list })
    local all = TC.Appearances.List("mainhand")
    equal(#all, 18, "nine swords with 3001 and nine more daggers, 3001 once")
    -- swords (14) come before daggers (16), each in Collections' order (minIlvl)
    equal(ids(all):sub(1, 30), "3001,4001,4002,4003,4004,4005,", "swords first, 3001 from its first category")
    equal(all[1].category, CAT.OneHSword, "3001's category is the first that lists it")
    equal(all[10].id, 3002, "then the daggers")
    equal(all[10].category, CAT.Dagger, "a dagger's category")
    c.listed = {}
    local daggers = TC.Appearances.List("mainhand", CAT.Dagger)
    equal(#daggers, 10, "daggers only")
    equal(listedText(c), "16@16", "one category read for the weapon type")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("slots: weapon types come from GetCategoryInfo flags when it answers, else the fixed split", function()
    -- the client also lets daggers into the off hand
    local info = { [16] = { "Daggers", true, false, true, true, false }, [18] = { "Shields", true, false, false, true, false },
        [19] = { "Held In Off-hand", true, false, false, true, false }, [5] = { "Shirt", false, false, false, false, false } }
    local c = boot({ categoryInfo = info })
    local function text(types)
        local out = {}
        for i, t in ipairs(types) do out[i] = t.category .. "=" .. t.name end
        return table.concat(out, ",")
    end
    local learnt
    TC.Appearances.LearnWeaponTypes(function(l) learnt = l end)
    -- the pass runs one class a frame
    c.advance(1)
    check(learnt, "learnt")
    -- the character's own class (a Warlock) also gets what it can learn
    -- (testpass F10), named by the client's subclass names
    local own = "14=Subclass 2.7,16=Daggers,23=Subclass 2.10"
    for _, case in ipairs({ { 9, own }, { 1, "16=Daggers" }, { "every class", own } }) do
        local class = case[1]
        local classID, who = tonumber(class), " for " .. class
        equal(text(TC.Appearances.WeaponTypes("offhand", learnt, classID)), "16=Daggers,18=Shields,19=Held In Off-hand",
            "off hand by flags" .. who)
        equal(text(TC.Appearances.WeaponTypes("mainhand", learnt, classID)), case[2], "main hand by flags" .. who)
        -- no flag fits Ranged: the fixed split (F4)
        equal(text(TC.Appearances.WeaponTypes("ranged", learnt, classID)),
            "12=Subclass 2.19,25=Subclass 2.2,26=Subclass 2.3,27=Subclass 2.18", "ranged by flags" .. who)
    end
    equal(text(TC.Appearances.WeaponTypes("head", learnt)), "", "an armor slot has none")
    c = boot({ noCategoryInfo = true })
    TC.Appearances.LearnWeaponTypes(function(l) learnt = l end)
    c.advance(1)
    equal(learnt, false, "nothing answers: the fixed split")
    equal(c.pendingTimers(), 0, "no timer left")
    -- the client's subclass names (the fake's "Subclass class.subclass")
    equal(text(TC.Appearances.WeaponTypes("offhand", learnt, 9)), "18=Subclass 4.6,19=Subclass 4.0", "off hand, fixed split")
    equal(text(TC.Appearances.WeaponTypes("ranged", learnt, 2)),
        "12=Subclass 2.19,25=Subclass 2.2,26=Subclass 2.3,27=Subclass 2.18", "ranged, fixed split")
end)

test("slots: a weapon slot's several reads leave Collections as found and write no class filter, also when one raises", function()
    for _, opts in ipairs({ { classFilter = 8 }, { classFilter = 8, listRaisesFor = CAT.Dagger } }) do
        local c = boot(opts)
        local before = c.snapshot()
        local ok = pcall(TC.Appearances.List, "mainhand")
        equal(ok, opts.listRaisesFor == nil, "List succeeds unless a read raises")
        sameState(before, c.snapshot(), "after main hand with " .. tostring(opts.listRaisesFor))
        equal(c.setClassCalls, nil, "SetClassFilter calls for ten reads")
    end
end)

test("slots: DisplaySource of a weapon uses the category it was listed from", function()
    local c = boot({ appearances = manySlots() })
    local dagger = TC.Appearances.List("mainhand", CAT.Dagger)[1]
    equal(TC.Appearances.DisplaySource(dagger), dagger.id * 10 + 3, "display source")
    equal(TC.Appearances.IsCollected(dagger), false, "collected rule for a weapon")
    c.collectedSources[dagger.id * 10 + 2] = true
    equal(TC.Appearances.IsCollected(dagger), true, "collected rule after collecting a weapon")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

-- One scan of the slot; answers the query sent and the done answer.
local function scanSlot(c, slot, types)
    local r = {}
    TC.Scan.Run(slot, function() end, function(result, reason) r.result, r.reason = result, reason end, types)
    c.advance(30)
    r.query = c.ah.sends[#c.ah.sends] and c.ah.sends[#c.ah.sends].query
    return r
end

test("slots: every slot's scan sends the filter entries of spec 4.3, each with its subclass; chest has eight", function()
    -- spec 4.3 in numbers: class.subclass.inventoryType (- when none)
    local four = function(inv) return ("4.1.%d,4.2.%d,4.3.%d,4.4.%d"):format(inv, inv, inv, inv) end
    local expected = { head = four(1), shoulder = four(3), back = "4.1.16", chest = four(5) .. "," .. four(20),
        shirt = "4.0.4", tabard = "4.0.19", wrist = four(9), hands = four(10), waist = four(6), legs = four(7),
        feet = four(8), mainhand = "2.0.-,2.7.-,2.4.-,2.15.-,2.13.-,2.1.-,2.8.-,2.5.-,2.10.-,2.6.-",
        offhand = "4.6.-,4.0.23", ranged = "2.19.-,2.2.-,2.3.-,2.18.-" }
    for _, key in ipairs(SLOT_KEYS) do
        local c = boot()
        local r = scanSlot(c, key)
        check(r.result, key .. ": a result, got " .. tostring(r.reason))
        local out = {}
        for i, e in ipairs(r.query.itemClassFilters) do
            check(type(e.subClassID) == "number", key .. " entry " .. i .. " has a subclass")
            out[i] = e.classID .. "." .. e.subClassID .. "." .. (e.inventoryType or "-")
        end
        equal(table.concat(out, ","), expected[key], key .. " filter entries")
        if key == "chest" then equal(#out, 8, "chest entries") end
    end
end)

test("slots: a slot whose filter needs a missing enum member fails alone", function()
    local c = boot({ noEnumMembers = { { "InventoryType", "IndexCloakType" } } })
    local r = scanSlot(c, "back")
    equal(r.result, nil, "back fails")
    check(tostring(r.reason):find("Enum"), "the reason, got " .. tostring(r.reason))
    equal(#c.ah.sends, 0, "nothing sent for back")
    for _, key in ipairs({ "head", "chest", "mainhand", "offhand", "ranged" }) do
        check(scanSlot(c, key).result, key .. " still scans")
    end
end)

-- The state on the many-slot fixture, after the first Refresh.
local function slotState(opts)
    opts = opts or {}
    opts.appearances = opts.appearances or manySlots()
    local c = bootState(opts)
    TC.BrowserState.Refresh()
    return c
end
local function state() return TC.BrowserState end

test("testpass F9: a slot whose read raises or answers nothing leaves the other slots as they were", function()
    for _, way in ipairs({ "raises", "answers nothing" }) do
        local opts = { appearances = manySlots() }
        if way == "raises" then
            opts.listRaisesFor = CAT.Head
        else
            for i = #opts.appearances, 1, -1 do
                if (opts.appearances[i].category or CAT.Head) == CAT.Head then table.remove(opts.appearances, i) end
            end
        end
        local c = slotState(opts)
        noneFound(state().View(), way .. ": head")
        state().SelectSlot("legs")
        local v = state().View()
        equal(v.empty, nil, way .. ": legs has no empty state")
        equal(#v.tiles, 24, way .. ": legs' tiles")
        equal(v.count, "30 appearances", way .. ": legs' count")
        state().SelectSlot("head")
        noneFound(state().View(), way .. ": head again")
        equal(#c.errors, way == "raises" and 1 or 0, way .. ": errors reported")
    end
end)

test("state: the slot row answers the 14 slots in their groups with the chosen one; the start slot is Head", function()
    slotState()
    local v = state().View()
    equal(#v.slots, 14, "slots")
    equal(v.slots[1].key, "head", "first slot")
    equal(v.slots[1].selected, true, "Head chosen at the start")
    equal(v.slots[12].name, "Main hand", "twelfth slot")
    equal(v.slots[12].group, 3, "its group")
    state().SelectSlot("legs")
    v = state().View()
    equal(v.slots[1].selected, false, "Head no longer chosen")
    equal(v.slots[10].selected, true, "Legs chosen")
    equal(chosenSlot(v), "Legs", "slot title")
    equal(v.count, "30 appearances", "legs count under Not collected")
end)

test("state: a slot click in All goes to page 1, closes the list, keeps the Filter and sends nothing", function()
    local c = slotState()
    state().SetFilter("all")
    state().NextPage()
    state().ClickTile(state().View().tiles[1].appearance)
    c.advance(10)
    local sends = #c.ah.sends
    state().SelectSlot("legs")
    local v = state().View()
    equal(v.page, 1, "page")
    equal(v.list, nil, "item list closed")
    equal(v.filter, "All", "Filter kept")
    -- ledger (slice B): no mode; For sale only and the sort kept; the
    -- status line's not-scanned text
    equal(v.forSaleOnly, false, "For sale only kept")
    equal(v.status, "Not scanned yet", "status line")
    c.advance(30)
    equal(#c.ah.sends, sends, "browses after the slot click")
end)

test("state: with Scan when shown a slot click scans once; back on a scanned slot its kept result shows and nothing is sent", function()
    local c = slotState()
    c.ah.listings = { listing("Item 10101", 10101, 500), listing("Item 20011", 20011, 300) }
    shownScanning()
    sweep()
    c.advance(10)
    equal(#c.ah.sends, 1, "browses for head")
    equal(tileIDs(state().View()), "1010", "head's tile")
    state().SelectSlot("legs")
    equal(#c.ah.sends, 2, "legs scanned at once")
    equal(state().View().status, "Scanning Legs", "status while scanning legs")
    c.advance(10)
    equal(tileIDs(state().View()), "2001", "legs' tile, never head's")
    c.advance(4 * 60)
    state().SelectSlot("head")
    local v = state().View()
    equal(#c.ah.sends, 2, "no browse on going back to head")
    equal(tileIDs(v), "1010", "head's kept result")
    equal(v.status, "Scanned 4 min ago", "with its age")
    state().SelectSlot("legs")
    equal(tileIDs(state().View()), "2001", "legs' kept result")
    equal(#c.ah.sends, 2, "no browse on going back to legs")
end)

test("state: the weapon type dropdown is answered on weapon slots only, starts on All weapon types and narrows without sending", function()
    local c = slotState()
    c.ah.listings = { listing("Item 30011", 30011, 500), listing("Item 40011", 40011, 300) }
    equal(state().View().weaponTypes, nil, "no dropdown on head")
    state().SetFilter("all")
    -- every class's weapon types (TC-38)
    state().SelectClass("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    local v = state().View()
    check(v.weaponTypes, "a dropdown on main hand")
    equal(v.weaponTypes.text, "All weapon types", "starts on All weapon types")
    equal(v.weaponTypes.entries[1].name, "All weapon types", "first entry")
    equal(v.weaponTypes.entries[1].value, nil, "its value")
    equal(#v.weaponTypes.entries, 11, "All weapon types and the ten main hand types")
    equal(v.weaponTypes.entries[5].name, "Daggers", "the client's name of the fourth type")
    equal(v.count, "18 appearances", "daggers and swords")
    state().NextPage()
    state().SelectWeaponType(CAT.Dagger)
    v = state().View()
    equal(v.weaponTypes.text, "Daggers", "the chosen type")
    equal(v.page, 1, "page after the weapon type")
    equal(v.count, "10 appearances", "daggers only")
    for _, tile in ipairs(v.tiles) do equal(tile.appearance.category, CAT.Dagger, "every tile a dagger") end
    equal(v.tiles[1].weapon, true, "a weapon tile")
    -- For sale narrows by it without a new scan
    sweep()
    c.advance(10)
    equal(#c.ah.sends, 1, "one scan of main hand")
    equal(tileIDs(state().View()), "3001", "the dagger for sale only")
    state().SelectWeaponType(nil)
    equal(tileIDs(state().View()), "4001,3001", "both, cheapest first")
    state().SelectWeaponType(CAT.OneHSword)
    equal(tileIDs(state().View()), "4001", "the sword only")
    equal(#c.ah.sends, 1, "no scan for a weapon type")
    -- each slot starts on All weapon types
    state().SelectSlot("ranged")
    equal(state().View().weaponTypes.text, "All weapon types", "ranged starts on All weapon types")
    state().SelectSlot("mainhand")
    equal(state().View().weaponTypes.text, "All weapon types", "main hand starts again on All weapon types")
    -- a weapon type with nothing
    catalogue()
    state().SelectWeaponType(CAT.Staff)
    state().SelectClass(9)
    v = state().View()
    -- ledger (slice B): the count says how many are for sale once the slot was scanned
    equal(v.count, "0 appearances, 0 for sale", "count with no staff")
    equal(v.empty.title, "No matches", "empty title")
    equal(v.empty.text, "No Main hand appearances for Warlock.", "empty text")
end)

test("state: a slot change during a scan leaves at most one scan in flight and no result under the wrong slot", function()
    local c = slotState()
    c.ah.pageSize = 1
    for i = 1, 4 do c.ah.listings[i] = listing("Item " .. (10001 + i * 10), 10001 + i * 10, i * 100) end
    c.ah.listings[5] = listing("Item 20011", 20011, 50)
    shownScanning()
    sweep()
    c.advance(0.26)
    -- head's scan has its first page; legs needs a scan: head's is stopped
    state().SelectSlot("legs")
    local v = state().View()
    equal(v.status, "Scanning Legs", "legs scanning")
    for _, tile in ipairs(v.tiles) do check(tile.placeholder, "only placeholders under legs while it scans") end
    c.advance(60)
    equal(#c.ah.sends, 2, "two browses, one after the other")
    -- the fake server ignores filters: legs gets all five rows, one a page
    equal(#c.ah.more, 4, "page requests: the four of legs, none of the stopped head scan")
    equal(tileIDs(state().View()), "2001", "legs' result only")
    state().SelectSlot("head")
    equal(#c.ah.sends, 3, "head was not kept and scans again")
    equal(state().View().status, "Scanning Head", "head scanning")
    -- a slot change in All during a scan: it finishes and is kept under its
    -- slot (ledger, slice B: All is Scan when shown off and the catalogue)
    c.advance(60)
    catalogue()
    state().SetScanWhenShown(false)
    state().ScanAgain()
    c.advance(0.26)
    state().SelectSlot("legs")
    check(state().View().status:find("^Scanned "), "legs shows its own scan")
    c.advance(60)
    equal(#c.ah.sends, 4, "no browse for the slot change in All")
    state().SelectSlot("head")
    equal(state().View().status, "Scanned just now", "head's Scan again finished and kept")
    check(state().View().tiles[1].strip ~= nil, "head's tiles carry its result")
end)

test("state: titles, status texts and empty states carry the slot's name; a check result is kept when the player returns", function()
    local c = slotState({ appearances = (function()
        local list = manySlots()
        for _, a in ipairs(Fake.appearances(3, 3, CAT.Shirt, 7000)) do list[#list + 1] = a end
        return list
    end)() })
    c.ah.listings = { listing("Item 20011", 20011, 500) }
    state().SelectSlot("shirt")
    local v = state().View()
    equal(chosenSlot(v), "Shirt", "title")
    equal(v.empty.text, "Every Shirt appearance for Warlock is collected.", "empty state")
    sweep()
    equal(state().View().status, "Scanning Shirt", "status while scanning")
    c.advance(10)
    -- ledger (slice B): Show Not collected is the first filter to leave
    -- nothing, so its empty state shows (the sweep view had its own)
    equal(state().View().empty.text, "Every Shirt appearance for Warlock is collected.", "For sale empty state")
    catalogue()
    state().SelectSlot("legs")
    state().ClickTile(state().View().tiles[1].appearance)
    c.advance(10)
    equal(state().View().tiles[1].price, "5s", "the check's price")
    state().SelectSlot("head")
    equal(state().View().tiles[1].strip, nil, "nothing of legs under head")
    state().SelectSlot("legs")
    local sends = #c.ah.sends
    equal(state().View().tiles[1].price, "5s", "the check kept on returning")
    state().ClickTile(state().View().tiles[1].appearance)
    equal(#c.ah.sends, sends, "no new check for the kept result")
    equal(state().View().list.foot.age, "Checked just now", "the list shows the check")
end)

test("state: the head's type line of a weapon is its weapon type", function()
    local c = slotState()
    state().SetFilter("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    state().SelectWeaponType(CAT.Dagger)
    state().ClickTile(state().View().tiles[1].appearance)
    c.advance(10)
    state().ClickTile(state().View().tiles[1].appearance)
    local l = state().View().list
    equal(l.typeText, "Daggers", "type line")
    equal(l.weapon, true, "a weapon list")
end)

test("state: a list opened from a scan names an item once its data is in, in its quality, and says Scanned until a check", function()
    local c = slotState({ items = { [10101] = { name = "Late Helm", quality = 3, bindType = 2, subType = "Cloth", load = 1 } } })
    c.ah.listings = { listing("Late Helm", 10101, 500) }
    sweep()
    c.advance(10)
    state().ClickTile(state().View().tiles[1].appearance)
    local row = state().View().list.rows[1]
    equal(row.name, nil, "no name before the item's data")
    c.advance(1.5)
    local l = state().View().list
    equal(l.rows[1].name, "Late Helm", "the name once the data is in")
    equal(l.rows[1].quality, 3, "its quality")
    equal(l.foot.age, "Scanned just now", "foot after the scan")
    state().CheckAgain()
    c.advance(10)
    equal(state().View().list.foot.age, "Checked just now", "foot after a check")
end)

-- The panel's slot buttons, in the row's order.
local function slotButtons(c)
    return findAll(c, function(w) return w.kind == "Button" and w.slot and w.ring end)
end

-- ledger (slice B): the toggles are gone, so the row starts at the grid's
-- left edge, x 28 (it was 136)
test("whole: the slot row's 14 buttons sit at x 64 (slice C, clear of the portrait), y 4, 31 wide, 2 apart and 19 between groups, with the ring on the chosen", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local buttons = slotButtons(c)
    equal(#buttons, 14, "slot buttons")
    local xs = {}
    for i, b in ipairs(buttons) do xs[i] = b.points[1].x end
    equal(table.concat(xs, ","), "64,97,130,163,196,229,262,312,345,378,411,461,494,527", "x positions")
    equal(buttons[14].points[1].x + 31 - 64, 494, "the row is 494 wide")
    -- the portrait: 62 square at x -5 of the window, the panel 5 right of it
    -- (SharedUIPanelTemplates.xml:581-585): it ends at the panel's x 52
    check(buttons[1].points[1].x - (-5 + 62 - 5) >= 10, "a gap of 10 or more after the portrait")
    check(buttons[14].points[1].x + 31 < 628, "the row ends before Search")
    equal(buttons[1].points[1].y, -4, "y")
    check(visible(buttons[1].ring) and not visible(buttons[2].ring), "the ring on Head only")
    buttons[2].scripts.OnEnter(buttons[2])
    equal(GameTooltip.text, "Shoulder", "the slot's name on hover")
    buttons[10].scripts.OnClick(buttons[10])
    check(visible(buttons[10].ring) and not visible(buttons[1].ring), "the ring on Legs")
    check(not textShown(c, "Legs"), "no slot title")
end)

-- ledger (slice B): All is Scan when shown off; the sweep's scan per slot
-- is Scan when shown on, ticked in the funnel, after the head's scan
test("whole: clicking through all 14 slots with Scan when shown off sends nothing; with it on exactly 14 browses", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local buttons = slotButtons(c)
    for _, b in ipairs(buttons) do b.scripts.OnClick(b); c.advance(1) end
    c.advance(30)
    equal(#c.ah.sends, 0, "browses in All")
    equal(#c.auctionTouches, 0, "C_AuctionHouse accesses in All")
    buttons[1].scripts.OnClick(buttons[1])
    funnelPick(c, "Scan prices when the tab opens")
    panelSweep(c)
    c.advance(10)
    for i = 2, 14 do buttons[i].scripts.OnClick(buttons[i]); c.advance(10) end
    -- and back through them all: every result is kept
    for _, b in ipairs(buttons) do b.scripts.OnClick(b); c.advance(1) end
    equal(#c.ah.sends, 14, "browses in For sale")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
    equal(#c.forbidden, 0, "forbidden calls: " .. table.concat(c.forbidden, ", "))
end)

test("whole: weapon tiles show on their own 24 model frames, made on the first weapon slot, and the dropdown on weapon slots only", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local function models() return #findAll(c, function(w) return w.kind == "DressUpModel" end) end
    local dropdown = selector(c, 157)
    check(dropdown and not visible(dropdown), "no weapon type dropdown on head")
    equal(models(), 24, "armor models only")
    local buttons = slotButtons(c)
    buttons[10].scripts.OnClick(buttons[10])
    equal(models(), 24, "still no weapon model on legs")
    -- swords are not a Warlock's (TC-38)
    TC.BrowserState.SelectClass("all")
    buttons[12].scripts.OnClick(buttons[12])
    c.advance(1)
    check(visible(dropdown), "the dropdown on main hand")
    equal(dropdown.text, "All weapon types", "its text")
    equal(models(), 24 + 18, "a weapon model per weapon tile shown")
    equal(#c.itemAppearances, 18, "weapons set on their models")
    local frames = tileFrames(c)
    check(visible(frames[1].weaponModel) and not visible(frames[1].model), "the weapon model shown, the armor one hidden")
    equal(c.itemAppearances[1].model, frames[1].weaponModel, "the weapon on the tile's weapon model")
    local _, choose = openMenu(c, dropdown)
    local sends = #c.ah.sends
    check(choose("Daggers"), "a Daggers entry")
    check(textShown(c, "10 appearances"), "count after choosing daggers")
    equal(dropdown.text, "Daggers", "dropdown text")
    equal(#c.ah.sends, sends, "no browse for the weapon type")
    -- the item list's head names the weapon type; it has no model
    frames[1].button.scripts.OnClick(frames[1].button)
    c.advance(10)
    frames[1].button.scripts.OnClick(frames[1].button)
    check(find(c, function(w) return w.text == "Daggers" and visible(w) and under(w, itemListFrame(c)) end),
        "the head's type line")
    equal(models(), 24 + 18, "no model made for the item list")
    buttons[1].scripts.OnClick(buttons[1])
    -- the armor type takes its place on head
    check(visible(dropdown) and dropdown.text == "All armor types", "the armor type dropdown on head")
    check(visible(frames[1].model) and not visible(frames[1].weaponModel), "armor model back on head")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("whole: the armor type dropdown sits in the weapon type's place on armor slots, narrows the tiles and is hidden on Back and weapon slots", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local dropdown = selector(c, 157)
    check(dropdown and not visible(dropdown), "hidden on head for a Warlock (cloth only)")
    TC.BrowserState.SelectClass(1)
    check(visible(dropdown), "shown on head for a Warrior")
    equal(dropdown.text, "All armor types", "its text")
    local texts, choose = openMenu(c, dropdown)
    equal(table.concat(texts, "|"), "All armor types|-|Subclass 4.1|Subclass 4.2|Subclass 4.3|Subclass 4.4", "its entries")
    local sends = #c.ah.sends
    check(choose("Subclass 4.4"), "a Plate entry")
    equal(dropdown.text, "Subclass 4.4", "its text after the choice")
    -- manySlots' items are the fake's cloth default: no plate head
    check(textShown(c, "No Head appearances (Subclass 4.4) for Warrior."), "the empty state")
    equal(#c.ah.sends, sends, "no browse for the armor type")
    local buttons = slotButtons(c)
    buttons[3].scripts.OnClick(buttons[3])
    check(not visible(dropdown), "hidden on back")
    buttons[12].scripts.OnClick(buttons[12])
    c.advance(1)
    check(visible(dropdown), "the weapon type on main hand")
    equal(dropdown.text, "All weapon types", "the weapon type's text")
    buttons[10].scripts.OnClick(buttons[10])
    equal(dropdown.text, "Subclass 4.4", "Plate again on legs")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

---------------------------------------------------------------- Fixes after review (F1 to F5)

-- What a model carries, as "inventory slot=source" in slot order.
local function carried(model)
    local keys, out = {}, {}
    for slotID in pairs(model.worn or {}) do keys[#keys + 1] = slotID end
    table.sort(keys)
    for i, slotID in ipairs(keys) do out[i] = slotID .. "=" .. model.worn[slotID] end
    return table.concat(out, ",")
end
local function undressCalls(c)
    local n = 0
    for _, w in ipairs(c.widgets) do n = n + (w.callCount.Undress or 0) end
    return n
end

test("F1: after Head, the Legs page carries only the Legs piece in the tiles", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local buttons = slotButtons(c)
    local frames = tileFrames(c)
    check(carried(frames[1].model):find("^1="), "Head's piece on tile 1, got " .. carried(frames[1].model))
    buttons[10].scripts.OnClick(buttons[10])
    local legs = TC.BrowserState.View().tiles[1].appearance
    check(carried(frames[1].model):find("^7=%d+$"), "only a Legs piece on tile 1, got " .. carried(frames[1].model))
    for i = 1, 24 do
        check(not carried(frames[i].model):find("1="), "no Head piece left on tile " .. i)
    end
    equal(legs.slot, "legs", "the slot of the tile")
end)

test("F1: two pages of one slot make no Undress call", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local buttons = slotButtons(c)
    buttons[10].scripts.OnClick(buttons[10])
    TC.BrowserState.SetFilter("all")
    local before = undressCalls(c)
    TC.BrowserState.NextPage()
    TC.BrowserState.PreviousPage()
    local frames = tileFrames(c)
    frames[1].button.scripts.OnClick(frames[1].button)
    equal(undressCalls(c), before, "Undress calls while paging within Legs")
    check(carried(frames[1].model):find("^7=%d+$"), "a Legs piece, got " .. carried(frames[1].model))
end)

-- Flags that put the one-hand weapons in the off hand too.
local function offhandFlags()
    local info = { [5] = { "Shirt", false, false, false, false, false } }
    for category = 13, 17 do info[category] = { "W" .. category, true, false, true, true, false } end
    info[18] = { "Shields", true, false, false, true, false }
    info[19] = { "Held In Off-hand", true, false, false, true, false }
    return info
end

-- Every class's weapon types, learnt over as many frames as the pass takes.
local function learnWeapons(c)
    local learnt
    TC.Appearances.LearnWeaponTypes(function(l) learnt = l end)
    c.advance(1)
    return learnt
end

test("F2: the off-hand scan reads every weapon type the flags list, with the fixed split unchanged", function()
    local c = boot({ categoryInfo = offhandFlags() })
    local r = scanSlot(c, "offhand", TC.Appearances.WeaponTypes("offhand", learnWeapons(c)))
    check(r.result, "a result, got " .. tostring(r.reason))
    local out = {}
    for i, e in ipairs(r.query.itemClassFilters) do out[i] = e.classID .. "." .. e.subClassID .. "." .. (e.inventoryType or "-") end
    equal(table.concat(out, ","), "2.0.-,2.7.-,2.4.-,2.15.-,2.13.-,4.6.-,4.0.23", "off hand entries by flags")
    c = boot({ noCategoryInfo = true })
    r = scanSlot(c, "offhand")
    out = {}
    for i, e in ipairs(r.query.itemClassFilters) do out[i] = e.classID .. "." .. e.subClassID .. "." .. (e.inventoryType or "-") end
    equal(table.concat(out, ","), "4.6.-,4.0.23", "off hand entries without an answer")
    -- a category the table has no entry for is left out and the scan runs
    local info = offhandFlags()
    info[28] = { "Warglaives", true, false, true, true, false }
    c = boot({ categoryInfo = info })
    r = scanSlot(c, "offhand", TC.Appearances.WeaponTypes("offhand", learnWeapons(c)))
    check(r.result, "a scan with an unknown category, got " .. tostring(r.reason))
    equal(#r.query.itemClassFilters, 7, "entries without the unknown category")
end)

test("F3: an appearance listed in two weapon categories shows under each, once under all weapon types, in both modes", function()
    local list = manySlots()
    list[#list + 1] = { id = 3001, uiOrder = 9, minIlvl = 0, sources = { 30011 }, category = CAT.OneHSword, classes = { [9] = true } }
    local c = slotState({ appearances = list })
    state().SetFilter("all")
    state().SelectClass("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    local function shownIDs() return tileIDs(state().View()) end
    equal(state().View().count, "18 appearances", "all weapon types")
    for _, category in ipairs({ CAT.Dagger, CAT.OneHSword }) do
        state().SelectWeaponType(category)
        local expected = #TC.Appearances.List("mainhand", category)
        equal(state().View().count, expected .. " appearances", "count for " .. category)
        local want = ids(TC.Appearances.List("mainhand", category))
        equal(table.concat((function() local t = {} for _, tile in ipairs(state().View().tiles) do t[#t + 1] = tile.appearance.id end return t end)(), ","),
            want, "tiles for " .. category)
    end
    state().SelectWeaponType(nil)
    c.ah.listings = { listing("Item 30011", 30011, 500), listing("Item 30021", 30021, 300) }
    sweep()
    c.advance(10)
    equal(shownIDs(), "3002,3001", "for sale, all weapon types, 3001 once")
    state().SelectWeaponType(CAT.OneHSword)
    equal(shownIDs(), "3001", "for sale under swords")
    state().SelectWeaponType(CAT.Dagger)
    equal(shownIDs(), "3002,3001", "for sale under daggers")
end)

test("F4: flags that fit nothing for a weapon slot leave it the fixed split", function()
    local info = { [16] = { "Daggers", true, false, true, false, false } }
    local c = boot({ categoryInfo = info })
    local learnt = learnWeapons(c)
    local out = {}
    for i, t in ipairs(TC.Appearances.WeaponTypes("ranged", learnt, 9)) do out[i] = t.category end
    equal(table.concat(out, ","), "12,25,26,27", "ranged by the fixed split")
    -- daggers by flags, widened for the Warlock's own class (testpass F10)
    equal(#TC.Appearances.WeaponTypes("mainhand", learnt, 9), 3, "main hand still by flags")
    c = slotState({ categoryInfo = info })
    state().SelectSlot("ranged")
    c.advance(1)
    equal(#state().View().weaponTypes.entries, 5, "All weapon types and the four ranged types")
    equal(state().View().count, "5 appearances", "bows are listed")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("testpass F10: the character's own class's weapon types include what it can learn; other classes keep the client's answer", function()
    local function cats(slot, learnt, class)
        local out = {}
        for i, t in ipairs(TC.Appearances.WeaponTypes(slot, learnt, class)) do out[i] = t.category end
        return table.concat(out, ",")
    end
    -- the measured answers (a Warlock): its own leaves out one-handed swords
    local c = boot()
    local learnt = learnWeapons(c)
    equal(cats("mainhand", learnt, 9), "14,16,23", "the Warlock's main hand with one-handed swords")
    equal(TC.Appearances.WeaponTypes("mainhand", learnt, 9)[1].name, "One-Handed Swords", "named as the client names it")
    equal(cats("offhand", learnt, 9) .. " | " .. cats("ranged", learnt, 9), "19 | 12", "the Warlock's off hand and ranged")
    -- every class answers daggers alone: only the own class is widened
    local daggers = {}
    for _, id in ipairs(Fake.CLASS_IDS) do daggers[id] = { 16 } end
    c = boot({ classCategories = daggers })
    learnt = learnWeapons(c)
    equal(cats("mainhand", learnt, 9), "14,16,23", "the Warlock widened by its table")
    equal(cats("mainhand", learnt, 8), "16", "the Mage keeps the client's answer")
    equal(cats("mainhand", learnt, 1), "16", "the Warrior keeps the client's answer")
    equal(cats("mainhand", learnt, nil), "14,16,23", "All classes: the union follows")
    -- no class answered for Ranged: not widened, the fixed split (F4)
    equal(cats("ranged", learnt, 9) .. " | " .. cats("ranged", learnt, 8), "12,25,26,27 | 12,25,26,27",
        "ranged: no class answered, the fixed split")
    check(TC.Appearances.WeaponTypes("mainhand", learnt, 9)[1].name, "a widened type no class answered has a name")
    -- a failed pass still falls back to the fixed split
    c = boot({ setClassRaises = true })
    learnt = learnWeapons(c)
    equal(learnt, false, "a failed pass")
    equal(cats("mainhand", learnt, 9), "13,14,15,16,17,20,21,22,23,24", "the fixed split")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("the weapon slots ask GetCategoryInfo once per weapon category and class in a visit (TC-38)", function()
    local c = slotState()
    local before = c.categoryInfoCalls
    for _, slot in ipairs({ "mainhand", "offhand", "ranged", "head", "mainhand" }) do state().SelectSlot(slot) end
    c.advance(1)
    equal(c.categoryInfoCalls - before, 9 * 16, "calls for categories 12 to 27 under nine classes, once")
    equal(c.setClassCalls, 10, "class filter writes: nine classes and the restore")
end)

---------------------------------------------------------------- Class filter (TC-32)

local ARMOR, WEAPON = 4, 2
local CLOTH, LEATHER, MAIL, PLATE, GENERIC = 1, 2, 3, 4, 0
-- Head appearances 101 to 107, in that order, one item per source (item id
-- = source id): 101 cloth, 102 leather, 103 mail, 104 plate, 105 an item
-- that gives no armor type, 106 Generic, 107 a plate and a leather item.
-- filler: that many more cloth appearances (ids 2001+, default items).
local function classFixture(filler, extraItems)
    local defs = {
        [1011] = { CLOTH, "Cloth Hood" }, [1021] = { LEATHER, "Leather Cap" }, [1031] = { MAIL, "Mail Coif" },
        [1041] = { PLATE, "Plate Helm" }, [1051] = { nil, "Odd Hat" }, [1061] = { GENERIC, "Generic Circlet" },
        [1071] = { PLATE, "Mixed Helm" }, [1072] = { LEATHER, "Mixed Cap" },
    }
    local items = {}
    for itemID, d in pairs(defs) do
        items[itemID] = { name = d[2], quality = 2, bindType = 2, subType = "Armor",
            classID = d[1] and ARMOR or nil, subClassID = d[1] }
    end
    for k, v in pairs(extraItems or {}) do items[k] = v end
    local list = {}
    for i = 1, 7 do
        local id = 100 + i
        list[i] = { id = id, uiOrder = 100 - i, sources = id == 107 and { 1071, 1072 } or { id * 10 + 1 },
            classes = { [9] = true } }
    end
    for _, a in ipairs(filler and filler > 0 and Fake.appearances(filler, 0, nil, 2000) or {}) do
        if not a.hide and a.classes[9] then a.uiOrder = -a.id; list[#list + 1] = a end
    end
    return { appearances = list, items = items }
end
local function shownIDs()
    local out = {}
    for i, tile in ipairs(TC.BrowserState.View().tiles) do out[i] = tile.appearance.id end
    return table.concat(out, ",")
end
local function classState(filler, opts)
    local o = classFixture(filler)
    for k, v in pairs(opts or {}) do o[k] = v end
    local c = bootState(o)
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    return c
end

test("class: All classes, then the client's nine classes in its order, the character's own marked and chosen", function()
    classState()
    local d = TC.BrowserState.View().classes
    check(d, "a class dropdown in the view")
    local names, values = {}, {}
    for i, e in ipairs(d.entries) do names[i], values[i] = e.name, tostring(e.value) end
    equal(table.concat(names, "|"), "All classes|Warrior|Paladin|Hunter|Rogue|Priest|Shaman|Mage|"
        .. "Warlock (this character)|Druid", "entries")
    equal(table.concat(values, ","), "all,1,2,3,4,5,7,8,9,11", "values")
    equal(d.text, "Warlock", "the chosen class")
    equal(d.classFile, "WARLOCK", "its class file, for the colour")
    equal(d.entries[9].selected, true, "the own class selected at the start")
    equal(d.entries[1].selected, false, "All classes not selected")
    TC.BrowserState.SelectClass("all")
    d = TC.BrowserState.View().classes
    equal(d.text, "All classes", "text for All classes")
    equal(d.classFile, nil, "no class colour for All classes")
    -- ledger (slice D2): All classes is remembered; a single class still
    -- starts the next visit on the own class
    TC.BrowserState.Reset()
    TC.BrowserState.Refresh()
    equal(TC.BrowserState.View().classes.text, "All classes", "a new visit keeps All classes (slice D2)")
    TC.BrowserState.SelectClass(8)
    TC.BrowserState.Reset()
    TC.BrowserState.Refresh()
    equal(TC.BrowserState.View().classes.text, "Warlock", "after a single class, a new visit starts on the own class")
end)

test("class: on an armor slot each class sees the armor types it wears; no armor type and Generic show for every class", function()
    classState()
    local expected = {
        [1] = "101,102,103,104,105,106,107", [2] = "101,102,103,104,105,106,107",
        [3] = "101,102,103,105,106,107", [7] = "101,102,103,105,106,107",
        [4] = "101,102,105,106,107", [11] = "101,102,105,106,107",
        [5] = "101,105,106", [8] = "101,105,106", [9] = "101,105,106",
    }
    equal(shownIDs(), expected[9], "the own class at the start")
    for _, classID in ipairs(Fake.CLASS_IDS) do
        TC.BrowserState.SelectClass(classID)
        equal(shownIDs(), expected[classID], "class " .. classID)
    end
    TC.BrowserState.SelectClass("all")
    equal(shownIDs(), "101,102,103,104,105,106,107", "All classes")
end)

test("class: without GetItemInfoInstant nothing is hidden", function()
    classState(0, { noItemInstant = true })
    TC.BrowserState.SelectClass(5)
    equal(shownIDs(), "101,102,103,104,105,106,107", "Priest without the call")
end)

test("class: Back, Shirt, Tabard and the weapon slots are not narrowed by armor type", function()
    local list, items = {}, {}
    for n, cat in ipairs({ CAT.Back, CAT.Shirt, CAT.Tabard, CAT.Dagger, CAT.Shield, CAT.Bow, CAT.Head }) do
        for _, a in ipairs(Fake.appearances(3, 0, cat, n * 1000)) do
            if not a.hide and a.classes[9] then
                list[#list + 1] = a
                for _, s in ipairs(a.sources) do
                    items[s] = { name = "Plate " .. s, quality = 2, bindType = 2, subType = "Plate",
                        classID = ARMOR, subClassID = PLATE }
                end
            end
        end
    end
    local c = bootState({ appearances = list, items = items })
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.SelectClass(9)
    equal(#TC.BrowserState.View().tiles, 0, "plate head is narrowed for a Warlock")
    -- a weapon slot only by the class's weapon types (TC-38): a Warlock has
    -- daggers, no shields and no bows
    local warlock = { back = 3, shirt = 3, tabard = 3, mainhand = 3, offhand = 0, ranged = 0 }
    for _, slot in ipairs({ "back", "shirt", "tabard", "mainhand", "offhand", "ranged" }) do
        TC.BrowserState.SelectSlot(slot)
        c.advance(1)
        equal(#TC.BrowserState.View().tiles, warlock[slot], slot .. " under Warlock")
    end
    TC.BrowserState.SelectClass(1)
    for _, slot in ipairs({ "mainhand", "offhand", "ranged" }) do
        TC.BrowserState.SelectSlot(slot)
        equal(#TC.BrowserState.View().tiles, 3, slot .. " under Warrior")
    end
end)

-- ledger (fix B, F6): the count has no total since slice B; it counts the
-- chosen class's appearances, 0 for a class with none of the slot
test("class: the count text counts the chosen class's appearances, and 0 for a class with none", function()
    classState()
    equal(TC.BrowserState.View().count, "3 appearances", "Warlock")
    TC.BrowserState.SelectClass("all")
    equal(TC.BrowserState.View().count, "7 appearances", "All classes")
    TC.BrowserState.SelectClass(3)
    TC.BrowserState.SetFilter("collected")
    local v = TC.BrowserState.View()
    equal(v.count, "0 appearances", "Hunter, Filter Collected")
    equal(v.empty.text, "No collected Head appearances for Hunter.", "the empty state names the chosen class")
    -- only the plate helm: Warrior has one, Warlock none
    local o = classFixture()
    local list = {}
    for _, a in ipairs(o.appearances) do if a.id == 104 then list[#list + 1] = a end end
    o.appearances = list
    bootState(o)
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.SelectClass(1)
    equal(TC.BrowserState.View().count, "1 appearance", "Warrior, one appearance")
    TC.BrowserState.SelectClass(9)
    v = TC.BrowserState.View()
    equal(v.count, "0 appearances", "Warlock, a class with none")
    equal(v.empty and v.empty.text, "No Head appearances for Warlock.", "the class's empty state")
end)

test("class: a change keeps slot, mode, Filter and search, goes to page 1, closes the list only when its appearance left, sends nothing", function()
    local c = classState(50)
    -- the filler's items are the fake's cloth default
    TC.BrowserState.SelectClass(1)
    local plate
    for _, tile in ipairs(TC.BrowserState.View().tiles) do if tile.appearance.id == 104 then plate = tile end end
    click(plate)
    c.advance(10)
    TC.BrowserState.SetSearch("e")
    local sends, more, changes = #c.ah.sends, #c.ah.more, c.changes
    TC.BrowserState.NextPage()
    equal(TC.BrowserState.View().page, 2, "page 2 before the change")
    TC.BrowserState.SelectClass(4)
    local v = TC.BrowserState.View()
    equal(v.page, 1, "page after the change")
    equal(v.list, nil, "the plate appearance's list closed under Rogue")
    equal(chosenSlot(v), "Head", "slot kept")
    -- ledger (slice B): no mode; For sale only kept
    equal(v.forSaleOnly, false, "For sale only kept")
    equal(v.filter, "All", "Filter kept")
    equal(v.search, "e", "search text kept")
    check(c.changes > changes, "the change notification fired")
    local leather
    for _, tile in ipairs(v.tiles) do if tile.appearance.id == 102 then leather = tile end end
    click(leather)
    c.advance(10)
    click(leather)
    sends, more = #c.ah.sends, #c.ah.more
    TC.BrowserState.SelectClass(11)
    v = TC.BrowserState.View()
    check(v.list and v.list.appearance.id == 102, "the leather appearance's list stays open under Druid")
    TC.BrowserState.SelectClass(11)
    c.advance(10)
    equal(#c.ah.sends, sends, "browses for class changes")
    equal(#c.ah.more, more, "page requests for class changes")
end)

test("class: a change keeps the weapon type", function()
    local c = slotState()
    state().SelectSlot("mainhand")
    c.advance(1)
    local daggers
    for _, e in ipairs(state().View().weaponTypes.entries) do if e.name == "Daggers" then daggers = e.value end end
    state().SelectWeaponType(daggers)
    state().SelectClass(1)
    equal(state().View().weaponTypes.text, "Daggers", "weapon type after the class change")
    equal(chosenSlot(state().View()), "Main hand", "slot after the class change")
end)

test("class: in For sale a class change narrows on the client without a scan", function()
    local o = classFixture(0)
    local c = bootState(o)
    TC.BrowserState.Refresh()
    for _, itemID in ipairs({ 1011, 1021, 1041 }) do
        c.ah.listings[#c.ah.listings + 1] = listing(o.items[itemID].name, itemID, itemID)
    end
    TC.BrowserState.SelectClass("all")
    sweep()
    c.advance(10)
    equal(shownIDs(), "101,102,104", "for sale under All classes, cheapest first")
    local sends = #c.ah.sends
    TC.BrowserState.SelectClass(5)
    equal(shownIDs(), "101", "for sale under Priest")
    -- ledger (slice B): the count says how many are for sale; no mode, For
    -- sale only kept
    equal(TC.BrowserState.View().count, "1 appearance, 1 for sale", "count under Priest")
    TC.BrowserState.SelectClass(4)
    equal(shownIDs(), "101,102", "for sale under Rogue")
    equal(TC.BrowserState.View().forSaleOnly, true, "For sale only kept")
    c.advance(10)
    equal(#c.ah.sends, sends, "browses for the class changes")
end)

test("class: no class filter write for another class, and no list read again", function()
    local c = classState()
    local reads = c.listCalls
    for _, classID in ipairs(Fake.CLASS_IDS) do TC.BrowserState.SelectClass(classID) end
    TC.BrowserState.SelectClass("all")
    TC.BrowserState.SelectSlot("legs")
    TC.BrowserState.SelectSlot("head")
    equal(c.setClassCalls, nil, "SetClassFilter calls")
    equal(c.listCalls, reads + 1, "list reads: legs once")
    equal(c.collections.classFilter, 9, "Collections' class filter")
end)

test("class: without the class list calls the dropdown holds All classes and the own class", function()
    classState(0, { noClassList = true })
    local d = TC.BrowserState.View().classes
    local names = {}
    for i, e in ipairs(d.entries) do names[i] = e.name end
    equal(table.concat(names, "|"), "All classes|Warlock (this character)", "entries")
    equal(d.text, "Warlock", "chosen")
end)

---------------------------------------------------------------- Armor type

-- in a block of its own, for the 200-local limit of the main chunk
do
-- The armor type dropdown's entry names, "|" between them, or "hidden".
local function armorNames()
    local d = TC.BrowserState.View().armorTypes
    if not d then return "hidden" end
    local names = {}
    for i, e in ipairs(d.entries) do names[i] = e.name end
    return table.concat(names, "|")
end
local ALL_FOUR = "All armor types|Subclass 4.1|Subclass 4.2|Subclass 4.3|Subclass 4.4"

test("armor type: All armor types, then the types the class wears in Cloth, Leather, Mail, Plate order, named by the client; hidden for a class of one type", function()
    classState()
    equal(armorNames(), "hidden", "Warlock wears cloth only")
    TC.BrowserState.SelectClass(1)
    equal(armorNames(), ALL_FOUR, "Warrior")
    local d = TC.BrowserState.View().armorTypes
    equal(d.text, "All armor types", "the text at the start")
    equal(d.entries[1].selected and d.entries[1].value == nil, true, "All armor types chosen, value nil")
    equal(d.entries[5].value, "Plate", "Plate's value")
    TC.BrowserState.SelectClass(3)
    equal(armorNames(), "All armor types|Subclass 4.1|Subclass 4.2|Subclass 4.3", "Hunter")
    TC.BrowserState.SelectClass(11)
    equal(armorNames(), "All armor types|Subclass 4.1|Subclass 4.2", "Druid")
    TC.BrowserState.SelectClass(8)
    equal(armorNames(), "hidden", "Mage")
    TC.BrowserState.SelectClass("all")
    equal(armorNames(), ALL_FOUR, "All classes")
end)

test("armor type: shown on the eight armor slots only, never with the weapon type", function()
    classState()
    TC.BrowserState.SelectClass(1)
    local armor = { head = true, shoulder = true, chest = true, waist = true, legs = true, feet = true, wrist = true, hands = true }
    for _, slot in ipairs(TC.Slots) do
        TC.BrowserState.SelectSlot(slot.key)
        local v = TC.BrowserState.View()
        equal(v.armorTypes ~= nil, armor[slot.key] == true, slot.key .. ": the armor type dropdown")
        check(not (v.armorTypes and v.weaponTypes), slot.key .. ": never both")
    end
end)

test("armor type: a choice narrows the list and its count to appearances with an item of that type; no type and Generic show under All armor types only", function()
    local c = classState()
    TC.BrowserState.SelectClass(1)
    local sends = #c.ah.sends
    TC.BrowserState.SelectArmorType("Plate")
    equal(shownIDs(), "104,107", "Plate: the plate helm and the plate-and-leather one")
    equal(TC.BrowserState.View().count, "2 appearances", "the count")
    equal(TC.BrowserState.View().armorTypes.text, "Subclass 4.4", "the text names the type")
    TC.BrowserState.SelectArmorType("Leather")
    equal(shownIDs(), "102,107", "Leather")
    TC.BrowserState.SelectArmorType("Mail")
    equal(shownIDs(), "103", "Mail")
    TC.BrowserState.SelectArmorType("Cloth")
    equal(shownIDs(), "101", "Cloth")
    TC.BrowserState.SelectArmorType(nil)
    equal(shownIDs(), "101,102,103,104,105,106,107", "All armor types: as before")
    equal(#c.ah.sends, sends, "nothing read from the auction house")
end)

test("armor type: the choice applies before Show, For sale only, Search and the sort, and goes to page 1", function()
    local o = classFixture(30)
    local c = bootState(o)
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.SelectClass("all")
    TC.BrowserState.NextPage()
    equal(TC.BrowserState.View().page, 2, "page 2 of 37 appearances")
    TC.BrowserState.SelectArmorType("Leather")
    local v = TC.BrowserState.View()
    equal(v.page, 1, "page 1 after the choice")
    equal(v.paging, false, "one page")
    TC.BrowserState.SetSearch("mixed")
    equal(shownIDs(), "107", "Search on the narrowed list")
    TC.BrowserState.SetSearch("")
    for _, itemID in ipairs({ 1021, 1041 }) do
        c.ah.listings[#c.ah.listings + 1] = listing(o.items[itemID].name, itemID, itemID)
    end
    sweep()
    c.advance(10)
    equal(shownIDs(), "102", "For sale only on the narrowed list")
    equal(TC.BrowserState.View().count, "1 appearance, 1 for sale", "the count")
end)

-- the empty list of a search names the filters that hide what it finds
local function emptyText()
    local e = TC.BrowserState.View().empty
    return e and e.text
end
local HIDDEN_PLATE = "1 Head appearance named like \"cloth hood\" is hidden by your filters."

test("search empty state: a look hidden by Show is named as hidden, not as missing", function()
    local c = classState()
    c.collectedSources[1011] = true
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("notCollected")
    TC.BrowserState.SetSearch("cloth hood")
    c.advance(1)
    equal(shownIDs(), "", "Show hides the collected look")
    equal(emptyText(), HIDDEN_PLATE, "the message")
    TC.BrowserState.SetSearch("hood")
    equal(emptyText(), "1 Head appearance named like \"hood\" is hidden by your filters.", "the message follows the search")
end)

test("search empty state: under Show All the same look is a tile and no message is given", function()
    local c = classState()
    c.collectedSources[1011] = true
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.SetSearch("cloth hood")
    c.advance(1)
    equal(shownIDs(), "101", "the tile")
    equal(emptyText(), nil, "no empty state")
end)

test("search empty state: a search nothing in the slot matches keeps its message", function()
    local c = classState()
    c.collectedSources[1011] = true
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("notCollected")
    TC.BrowserState.SetSearch("owl")
    c.advance(1)
    equal(emptyText(), "No Head appearance has an item named like \"owl\".", "the old message")
end)

test("search empty state: looks the armor type hides are named as hidden", function()
    local c = classState()
    TC.BrowserState.SelectClass(1)
    TC.BrowserState.SelectArmorType("Plate")
    TC.BrowserState.SetSearch("cloth hood")
    c.advance(1)
    equal(shownIDs(), "", "Plate hides the cloth look")
    equal(emptyText(), HIDDEN_PLATE, "the message")
    TC.BrowserState.SetSearch("hood")
    equal(emptyText(), "1 Head appearance named like \"hood\" is hidden by your filters.", "the message follows the search")
    TC.BrowserState.SetSearch("owl")
    equal(emptyText(), "No Head appearance has an item named like \"owl\".", "nothing in the slot: the old message")
end)

test("armor type: the item list of an appearance of two types lists only the items of the chosen type", function()
    local c = classState()
    TC.BrowserState.SelectClass(1)
    openChecked(c, tileOf(107))
    local function rows()
        local out = {}
        for i, row in ipairs(TC.BrowserState.View().list.rows) do out[i] = row.name end
        return table.concat(out, ",")
    end
    equal(rows(), "Mixed Helm,Mixed Cap", "All armor types: both items, as before")
    TC.BrowserState.SelectArmorType("Plate")
    equal(rows(), "Mixed Helm", "Plate: the plate item")
    TC.BrowserState.SelectArmorType("Leather")
    equal(rows(), "Mixed Cap", "Leather: the leather item")
end)

test("armor type: kept between visits and sessions, one choice for every armor slot", function()
    local c = classState()
    TC.BrowserState.SelectClass("all")
    TC.BrowserState.SelectArmorType("Plate")
    equal(TransmogCheckerDB.browser.armorType, "Plate", "saved")
    TC.BrowserState.SelectSlot("legs")
    equal(TC.BrowserState.View().armorTypes.text, "Subclass 4.4", "Plate on legs")
    TC.BrowserState.SelectSlot("back")
    TC.BrowserState.SelectSlot("head")
    equal(TC.BrowserState.View().armorTypes.text, "Subclass 4.4", "Plate after Back")
    TC.BrowserState.Reset()
    TC.BrowserState.Refresh()
    equal(TC.BrowserState.View().armorTypes.text, "Subclass 4.4", "a new visit keeps Plate")
    equal(shownIDs(), "104,107", "and narrows by it")
    -- after a reload
    local o = classFixture()
    o.saved = { show = "all", class = "all", armorType = "Mail" }
    bootState(o)
    TC.BrowserState.Refresh()
    equal(TC.BrowserState.View().armorTypes.text, "Subclass 4.3", "restored after a reload")
    equal(shownIDs(), "103", "and narrows by it")
    -- a malformed value is All armor types
    o.saved = { show = "all", class = "all", armorType = "Silk" }
    bootState(o)
    equal(TC.BrowserState.View().armorTypes.text, "All armor types", "a malformed value")
    equal(o.saved.armorType, "all", "written back as all")
end)

test("armor type: a class that cannot wear the chosen type goes back to All armor types, and that is saved", function()
    classState()
    TC.BrowserState.SelectClass(1)
    TC.BrowserState.SelectArmorType("Leather")
    TC.BrowserState.SelectClass(3)
    equal(TC.BrowserState.View().armorTypes.text, "Subclass 4.2", "Hunter keeps Leather")
    TC.BrowserState.SelectArmorType("Mail")
    TC.BrowserState.SelectClass(4)
    equal(TC.BrowserState.View().armorTypes.text, "All armor types", "Rogue has no Mail")
    equal(TransmogCheckerDB.browser.armorType, "all", "saved")
    TC.BrowserState.SelectClass(1)
    equal(TC.BrowserState.View().armorTypes.text, "All armor types", "back on Warrior: still All")
    TC.BrowserState.SelectArmorType("Cloth")
    TC.BrowserState.SelectClass(8)
    TC.BrowserState.SelectClass(1)
    equal(TC.BrowserState.View().armorTypes.text, "All armor types", "Mage hides the dropdown, so Cloth is dropped")
    -- a saved type the own class (Warlock) cannot wear, after a reload
    local o = classFixture()
    o.saved = { show = "all", armorType = "Plate" }
    bootState(o)
    TC.BrowserState.Refresh()
    equal(shownIDs(), "101,105,106", "the Warlock's list, not narrowed")
    equal(o.saved.armorType, "all", "saved as all")
end)

test("armor type: Reset filters clears it; a chosen type lights the mark as the weapon type does", function()
    classState()
    TC.BrowserState.SelectClass("all")
    TC.BrowserState.ResetFilters()
    equal(TC.BrowserState.View().filtersChanged, false, "nothing to reset")
    TC.BrowserState.SelectArmorType("Mail")
    equal(TC.BrowserState.View().filtersChanged, true, "a chosen type is an active filter")
    TC.BrowserState.ResetFilters()
    local v = TC.BrowserState.View()
    equal(v.armorTypes.text, "All armor types", "back on All armor types")
    equal(TransmogCheckerDB.browser.armorType, "all", "saved")
    equal(v.filtersChanged, false, "nothing to reset after")
    equal(v.filter, "Not collected", "Show back on its default too")
end)

test("armor type: an empty list names the slot and the type, and the class where one is chosen", function()
    local o = classFixture()
    local list = {}
    for _, a in ipairs(o.appearances) do if a.id == 104 then list[#list + 1] = a end end
    o.appearances = list
    bootState(o)
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.SelectClass("all")
    TC.BrowserState.SelectArmorType("Cloth")
    local v = TC.BrowserState.View()
    equal(v.count, "0 appearances", "the count")
    equal(v.empty and v.empty.title, "No matches", "the title")
    equal(v.empty and v.empty.text, "No Head appearances (Subclass 4.1).", "All classes")
    TC.BrowserState.SelectClass(1)
    v = TC.BrowserState.View()
    equal(v.empty and v.empty.text, "No Head appearances (Subclass 4.1) for Warrior.", "Warrior")
end)

test("armor type: without GetItemInfoInstant there is no dropdown and nothing is hidden", function()
    classState(0, { noItemInstant = true })
    TC.BrowserState.SelectClass(1)
    equal(armorNames(), "hidden", "no dropdown")
    equal(shownIDs(), "101,102,103,104,105,106,107", "the whole list")
end)
end

---------------------------------------------------------------- Search (TC-32)

-- Head appearances: 201 (items 2011 "Willow Hood", cached, and 2012 "Owl
-- Mask", loading 0.5 s after the request), 202 ("Linen Cap", cached), 203
-- ("Silk Cowl", whose load fails), 204 ("Shadow Hood", never loads).
local function searchState(opts)
    opts = opts or {}
    opts.appearances = opts.appearances or {
        { id = 201, uiOrder = 9, sources = { 2011, 2012 }, classes = { [9] = true } },
        { id = 202, uiOrder = 8, sources = { 2021 }, classes = { [9] = true } },
        { id = 203, uiOrder = 7, sources = { 2031 }, classes = { [9] = true } },
        { id = 204, uiOrder = 6, sources = { 2041 }, classes = { [9] = true } },
    }
    opts.items = opts.items or {
        [2011] = { name = "Willow Hood", quality = 2, bindType = 2 },
        [2012] = { name = "Owl Mask", quality = 2, bindType = 2, load = 0.5 },
        [2021] = { name = "Linen Cap", quality = 2, bindType = 2 },
        [2031] = { name = "Silk Cowl", quality = 2, bindType = 2, load = "fail" },
        [2041] = { name = "Shadow Hood", quality = 2, bindType = 2, load = "never" },
    }
    local c = bootState(opts)
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    return c
end
local function requestsOf(c, itemID)
    local n = 0
    for _, id in ipairs(c.loadRequests) do if id == itemID then n = n + 1 end end
    return n
end

test("search: case does not matter and any part of a name matches", function()
    searchState()
    TC.BrowserState.SetSearch("HOOD")
    equal(shownIDs(), "201", "HOOD (Shadow Hood never loaded)")
    TC.BrowserState.SetSearch("inen c")
    equal(shownIDs(), "202", "a middle part")
    TC.BrowserState.SetSearch("")
    equal(shownIDs(), "201,202,203,204", "empty text")
    equal(TC.BrowserState.View().count, "4 appearances", "count without search")
    TC.BrowserState.SetSearch("cap")
    equal(TC.BrowserState.View().count, "1 appearance", "count with search")
end)

test("search: an appearance of two items matches by either, also by a name that loads later, and the view is told", function()
    local c = searchState()
    TC.BrowserState.SetSearch("willow")
    equal(shownIDs(), "201", "by the first item")
    TC.BrowserState.SetSearch("owl m")
    equal(shownIDs(), "", "the second item's name not loaded yet")
    local changes = c.changes
    c.advance(1)
    equal(shownIDs(), "201", "by the second item once it loaded")
    check(c.changes > changes, "the change notification fired for the name")
end)

test("search: the first keystroke on a slot asks for the missing names, 20 per frame; a later one asks nothing", function()
    local list, items = {}, {}
    for i = 1, 45 do
        list[i] = { id = 300 + i, uiOrder = -i, sources = { 3000 + i }, classes = { [9] = true } }
        items[3000 + i] = { name = "Name " .. i, quality = 2, bindType = 2, load = 5 }
    end
    list[46] = { id = 400, uiOrder = -50, sources = { 4000 }, classes = { [9] = true } }
    local c = searchState({ appearances = list, items = items })
    TC.BrowserState.SelectClass(5)
    TC.BrowserState.SelectSlot("legs")
    TC.BrowserState.SelectSlot("head")
    c.advance(3)
    equal(#c.loadRequests, 0, "item data requests before any search")
    TC.BrowserState.SetSearch("n")
    equal(#c.loadRequests, 20, "requests on the first keystroke")
    c.frame()
    equal(#c.loadRequests, 40, "after one frame")
    c.frame()
    equal(#c.loadRequests, 45, "after two frames: every missing name, the cached one not")
    TC.BrowserState.SetSearch("na")
    TC.BrowserState.SetSearch("")
    TC.BrowserState.SetSearch("nam")
    c.advance(10)
    equal(#c.loadRequests, 45, "requests after later keystrokes")
    equal(shownIDs(), "301,302,303,304,305,306,307,308,309,310,311,312,313,314,315,316,317,318,319,320,321,322,323,324",
        "page 1 once the names loaded")
end)

test("search: an item whose load failed is not asked again in the visit, also not by a check", function()
    local c = searchState()
    TC.BrowserState.SetSearch("s")
    c.advance(1)
    equal(requestsOf(c, 2031), 1, "the failing item asked once")
    TC.BrowserState.SelectSlot("legs")
    TC.BrowserState.SelectSlot("head")
    TC.BrowserState.SetSearch("si")
    TC.BrowserState.SetSearch("")
    for _, tile in ipairs(TC.BrowserState.View().tiles) do
        if tile.appearance.id == 203 then click(tile) end
    end
    c.advance(5)
    equal(requestsOf(c, 2031), 1, "asked again after the failure")
    for _, tile in ipairs(TC.BrowserState.View().tiles) do
        if tile.appearance.id == 203 then click(tile) end
    end
    equal(TC.BrowserState.View().list.state, "cannot be sold", "its only item is not on this server")
    equal(#c.ah.sends, 0, "browses for it")
end)

test("search: For sale also matches the name of an item variant the scan found; All does not", function()
    local c = scanState(SAMPLE)
    c.ah.listings[#c.ah.listings + 1] = listing("Item 10501", 10501, 900, { itemSuffix = 7 })
    c.ah.keyNames["10501:7"] = "Item 10501 of the Owl"
    sweep()
    c.advance(10)
    TC.BrowserState.SetSearch("OWL")
    -- the keystroke asks for the variant's name; it is not known yet
    equal(shownIDs(), "", "before the client has the variant's name")
    c.advance(1)
    -- the client's event for the item (the panel forwards it)
    TC.BrowserState.KeyInfoReceived(10501)
    c.advance(1)
    equal(shownIDs(), "1050", "the variant's name matches in For sale")
    TC.BrowserState.SetSearch("item 1010")
    equal(shownIDs(), "1010", "an item name matches in For sale")
    TC.BrowserState.SetSearch("owl")
    catalogue()
    equal(shownIDs(), "", "All matches item names only")
end)

test("search: typing goes to page 1; Clear search ends the empty state", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    TC.BrowserState.NextPage()
    TC.BrowserState.SetSearch("item 1")
    equal(TC.BrowserState.View().page, 1, "page after typing")
    TC.BrowserState.SetSearch("owl")
    local v = TC.BrowserState.View()
    equal(#v.tiles, 0, "tiles")
    equal(v.empty.title, "No matches", "empty title")
    equal(v.empty.text, "No Head appearance has an item named like \"owl\".", "empty text")
    equal(v.empty.button, "Clear search", "empty button")
    v.empty.action()
    v = TC.BrowserState.View()
    equal(v.search, "", "search after Clear search")
    equal(#v.tiles, 24, "tiles after Clear search")
    equal(v.empty, nil, "no empty state")
    equal(#c.ah.sends, 0, "browses")
end)

test("search: the text is kept across slot, class and mode changes and cleared when the auction window closes", function()
    local c = scanState(SAMPLE)
    TC.BrowserState.SetSearch("Item 1")
    TC.BrowserState.SelectSlot("legs")
    TC.BrowserState.SelectClass(1)
    sweep()
    TC.BrowserState.SelectSlot("head")
    c.advance(10)
    equal(TC.BrowserState.View().search, "Item 1", "kept")
    TC.BrowserState.Reset()
    TC.BrowserState.Refresh()
    equal(TC.BrowserState.View().search, "", "cleared by a new visit")
end)

test("search: typing and clearing send nothing to the auction house", function()
    local c = searchState()
    for _, text in ipairs({ "w", "wi", "wil", "", "owl", "zzz", "" }) do
        TC.BrowserState.SetSearch(text)
        c.advance(1)
    end
    equal(#c.ah.sends, 0, "browses")
    equal(#c.ah.more, 0, "page requests")
    equal(#c.forbidden, 0, "forbidden calls")
end)

---------------------------------------------------------------- Check: items not on this server (TC-32)

local function failedState(defs, listings)
    local items, sources = {}, {}
    for i, d in ipairs(defs) do
        sources[i] = d[1]
        items[d[1]] = { name = d[2], quality = 2, bindType = BOE, subType = "Cloth", load = d[3] }
    end
    local c = bootState({ appearances = { { id = 1, uiOrder = 1, sources = sources, classes = { [9] = true } } },
        items = items })
    c.ah.listings = listings or {}
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    click(TC.BrowserState.View().tiles[1])
    c.advance(10)
    return c, TC.BrowserState.View()
end

test("check: an item whose load failed is not looked up and not counted; with one found the list is Found, 1 item", function()
    local c, v = failedState({ { 11, "Willow Boots" }, { 12, "Ivy Boots", "fail" } }, { listing("Willow Boots", 11, 500) })
    equal(sentNames(c), "Willow Boots", "names browsed")
    click(v.tiles[1])
    v = TC.BrowserState.View()
    equal(v.list.state, "found", "list state")
    equal(v.list.foot.note, nil, "no Could not check line")
    c, v = failedState({ { 11, "Willow Boots" }, { 12, "Ivy Boots", "fail" } })
    click(v.tiles[1])
    v = TC.BrowserState.View()
    equal(v.list.state, "not for sale", "the found item not listed")
    equal(v.tiles[1].strip, "not for sale", "strip")
end)

test("check: every item failed to load gives Cannot be sold and sends nothing", function()
    local c, v = failedState({ { 11, "Willow Boots", "fail" }, { 12, "Ivy Boots", "fail" } })
    equal(#c.ah.sends, 0, "browses")
    click(v.tiles[1])
    v = TC.BrowserState.View()
    equal(v.list.state, "cannot be sold", "list state")
    equal(v.tiles[1].strip, "not for sale", "strip")
end)

test("check: an item that never answers still gives Could not check", function()
    local c, v = failedState({ { 11, "Willow Boots" }, { 12, "Ivy Boots", "never" } })
    equal(v.list, nil, "no flyout for a check that kept nothing")
    equal(v.tiles[1].strip, "no answer", "the strip says so")
    equal(sentNames(c), "Willow Boots", "names browsed")
end)

---------------------------------------------------------------- Whole: class and Search (TC-32)

local function searchBox(c)
    return find(c, function(w) return w.kind == "EditBox" end)
end
-- Opens the funnel's menu; answers the texts of its class submenu, without
-- the line, and a function choosing an entry by its text.
local function classEntries(c)
    openMenu(c, funnelOf(c))
    for _, e in ipairs(c.menuEntries()) do
        -- the class submenu (slice B: after the Source submenu)
        if e ~= "-" and e.submenu and e.text:find("^Class: ") then
            local names = {}
            for _, s in ipairs(e.submenu) do if s ~= "-" then names[#names + 1] = s.text end end
            return names, c.choose, e.text
        end
    end
end

test("whole: Search at x 628 (slice C), y 9, 108 x 20 with its placeholder; Escape in it keeps the window", function()
    local c, tabs = visitTwice(classFixture(0))
    tabs[1].scripts.OnClick(tabs[1])
    local box = searchBox(c)
    check(box and visible(box), "a shown search box")
    equal(box.width, 108, "search width")
    equal(box.height, 20, "search height")
    equal(box.points[1].x .. "," .. box.points[1].y, "628,-9", "search position")
    check(textShown(c, "Search"), "the placeholder")
    c.type(box, "x")
    check(not textShown(c, "Search"), "no placeholder while there is text")
    check(box.scripts.OnEscapePressed, "Escape has a handler")
    box.scripts.OnEscapePressed(box)
    equal(box.focus, false, "Escape clears the focus")
    check(AuctionHouseFrame:IsShown(), "the auction window stays open")
end)

test("whole: opening the tab, every class entry and typing send nothing and request no item data", function()
    local c, tabs = visitTwice(classFixture(0))
    tabs[1].scripts.OnClick(tabs[1])
    local labels, title = {}, nil
    for i = 1, 10 do
        local names, choose = classEntries(c)
        equal(#names, 10, "entries shown")
        labels[i] = names[i]
        choose(names[i])
        c.advance(1)
    end
    labels[11], labels[12], title = classEntries(c)
    equal(labels[9], "|cffWARLOCKWarlock (this character)|r", "the own entry, in its colour")
    equal(labels[1], "All classes", "the first entry")
    equal(title, "Class: |cffDRUIDDruid|r", "the submenu names Druid")
    check(textShown(c, "5 appearances"), "count under Druid")
    equal(#c.loadRequests, 0, "item data requests before typing")
    local box = searchBox(c)
    c.type(box, "cap")
    c.advance(3)
    check(textShown(c, "2 appearances"), "count after typing")
    c.type(box, "")
    c.advance(3)
    equal(#c.ah.sends, 0, "browses")
    equal(#c.ah.more, 0, "page requests")
    equal(#c.auctionTouches, 0, "C_AuctionHouse accesses (" .. table.concat(c.auctionTouches, ", ") .. ")")
end)

test("whole: Clear search empties the box; closing the window clears the search text", function()
    local c, tabs = visitTwice(classFixture(0))
    tabs[1].scripts.OnClick(tabs[1])
    local box = searchBox(c)
    c.type(box, "zzz")
    local clear = find(c, function(w) return w.kind == "Button" and w.text == "Clear search" and visible(w) end)
    check(clear, "a shown Clear search button")
    clear.scripts.OnClick(clear)
    equal(box.text, "", "box after Clear search")
    check(textShown(c, "3 appearances"), "count after Clear search")
    c.type(box, "cap")
    c.closeAuction()
    c.openAuction()
    tabs[1].scripts.OnClick(tabs[1])
    equal(box.text, "", "box after a new visit")
    equal(TC.BrowserState.View().search, "", "state after a new visit")
end)

test("whole: a weapon model's camera is never moved out", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local buttons = slotButtons(c)
    buttons[12].scripts.OnClick(buttons[12])
    c.advance(1)
    equal(frames[1].weaponModel.calls.SetCameraPosition, nil, "the weapon model's camera untouched")
end)

---------------------------------------------------------------- Fixes after review (TC-32)

-- The default 370 Head appearances, each source for sale as two item
-- variants (suffix 1 has a name, suffix 2 never does), the tab open, For
-- sale scanned.
local function keyRun()
    local apps = Fake.appearances(370, 5)
    local c, tabs = visitTwice({ appearances = apps })
    c.ah.pageSize = 500
    local n = 0
    for _, a in ipairs(apps) do
        if not a.hide then
            for _, s in ipairs(a.sources) do
                for suffix = 1, 2 do
                    n = n + 1
                    c.ah.listings[#c.ah.listings + 1] = listing("Item " .. s, s, 1000 + n, { itemSuffix = suffix })
                    if suffix == 1 then c.ah.keyNames[s .. ":1"] = "Item " .. s .. " of the Bear" end
                end
            end
        end
    end
    table.sort(c.ah.listings, function(a, b) return a.minPrice < b.minPrice end)
    tabs[1].scripts.OnClick(tabs[1])
    -- ledger (slice B): the sweep toggle is the funnel's sweep choices
    panelSweep(c)
    c.advance(20)
    return c, tabs, searchBox(c)
end

test("fix F1: Search in For sale asks each item key at most twice, 20 per frame, and View asks none", function()
    local c, _, box = keyRun()
    local base = c.ah.keyInfoCalls
    c.type(box, "z")
    equal(c.ah.keyInfoCalls - base, 20, "calls in the keystroke's frame")
    local most = 0
    for _ = 1, 400 do
        local before = c.ah.keyInfoCalls
        c.frame()
        most = math.max(most, c.ah.keyInfoCalls - before)
    end
    check(most <= 20, "at most 20 calls in a later frame, got " .. most)
    local keys, worst = 0, 0
    for _, count in pairs(c.ah.keyCount) do keys, worst = keys + 1, math.max(worst, count) end
    check(keys > 700, "the run asked for many keys, got " .. keys)
    check(worst <= 2, "no key asked more than twice, got " .. worst)
    local before = c.ah.keyInfoCalls
    for _ = 1, 10 do TC.BrowserState.View() end
    equal(c.ah.keyInfoCalls, before, "calls by ten Views")
    c.type(box, "bear")
    c.advance(2)
    check(#TC.BrowserState.View().tiles > 0, "a variant name that arrived makes its appearances match")
    equal(c.ah.keyInfoCalls, before, "calls by a keystroke over names already asked")
end)

test("fix F1: nothing is asked after leaving the tab or closing the window; coming back does not resume", function()
    local c, tabs, box = keyRun()
    c.type(box, "z")
    c.frame()
    selectBuy()
    tabs[1].frameRef:Hide()
    local base = c.ah.keyInfoCalls
    c.advance(5)
    c.fire("ITEM_KEY_ITEM_INFO_RECEIVED", 10011)
    c.advance(5)
    equal(c.ah.keyInfoCalls, base, "calls while the tab is left")
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(5)
    equal(c.ah.keyInfoCalls, base, "calls after coming back, with no keystroke")
    c.type(box, "zq")
    check(c.ah.keyInfoCalls > base, "the next keystroke asks again")
    c.frame()
    c.closeAuction()
    base = c.ah.keyInfoCalls
    c.advance(5)
    equal(c.ah.keyInfoCalls, base, "calls after the window closed")
end)

-- 45 Head appearances whose items load after 5 s, then 30 Legs ones likewise.
local function loaderFixture()
    local apps, items = {}, {}
    for i = 1, 45 do
        apps[i] = { id = 300 + i, uiOrder = -i, sources = { 3000 + i }, classes = { [9] = true } }
        items[3000 + i] = { name = "Name " .. i, quality = 2, bindType = 2, load = 5 }
    end
    for _, a in ipairs(Fake.appearances(30, 0, CAT.Legs, 2000)) do
        apps[#apps + 1] = a
        for _, s in ipairs(a.sources) do items[s] = { name = "Leg " .. s, quality = 2, bindType = 2, load = 5 } end
    end
    return searchState({ appearances = apps, items = items })
end
local function legRequests(c)
    local n = 0
    for _, id in ipairs(c.loadRequests) do if id > 20000 then n = n + 1 end end
    return n
end

test("fix F3: the name loader stops on leaving the tab, on closing, and for the old slot on a slot change", function()
    local c = loaderFixture()
    TC.BrowserState.SetSearch("n")
    equal(#c.loadRequests, 20, "requests on the keystroke")
    TC.BrowserState.Leave()
    c.advance(3)
    equal(#c.loadRequests, 20, "requests after leaving the tab")
    c = loaderFixture()
    TC.BrowserState.SetSearch("n")
    TC.BrowserState.Reset()
    c.advance(3)
    equal(#c.loadRequests, 20, "requests after the window closed")
    c = loaderFixture()
    TC.BrowserState.SetSearch("n")
    TC.BrowserState.SelectSlot("legs")
    c.advance(3)
    for id = 3021, 3045 do equal(requestsOf(c, id), 0, "the old slot's item " .. id .. " asked after the change") end
end)

test("fix F4: a kept search text is live on a new slot, 20 names per frame; with no text nothing is asked", function()
    local c = loaderFixture()
    TC.BrowserState.SetSearch("leg")
    TC.BrowserState.SelectSlot("legs")
    equal(legRequests(c), 20, "legs requests on the slot change")
    c.frame()
    equal(legRequests(c), 40, "after one frame")
    c.advance(1)
    equal(legRequests(c), 90, "every legs item once")
    c.advance(6)
    check(#TC.BrowserState.View().tiles > 0, "tiles appear as the names load")
    c = loaderFixture()
    TC.BrowserState.SelectSlot("legs")
    c.advance(3)
    equal(#c.loadRequests, 0, "requests on a slot change with empty text")
end)

test("fix F2: an appearance with a Cosmetic and a Leather item shows under a cloth class", function()
    local apps = { { id = 1, uiOrder = 1, sources = { 11, 12 }, classes = { [9] = true } },
        { id = 2, uiOrder = 2, sources = { 21 }, classes = { [9] = true } },
        { id = 3, uiOrder = 3, sources = { 31 }, classes = { [9] = true } } }
    local items = { [11] = { name = "Cos", quality = 2, bindType = 2, classID = 4, subClassID = 5 },
        [12] = { name = "Lea", quality = 2, bindType = 2, classID = 4, subClassID = 2 },
        [21] = { name = "Cos2", quality = 2, bindType = 2, classID = 4, subClassID = 5 },
        [31] = { name = "Lea2", quality = 2, bindType = 2, classID = 4, subClassID = 2 } }
    bootState({ appearances = apps, items = items })
    TC.BrowserState.Refresh()
    TC.BrowserState.SetFilter("all")
    local shown = {}
    for _, tile in ipairs(TC.BrowserState.View().tiles) do shown[#shown + 1] = tile.appearance.id end
    table.sort(shown)
    equal(table.concat(shown, ","), "1,2", "Warlock sees Cosmetic plus Leather and Cosmetic alone, not Leather alone")
end)

test("search: pattern characters and edge spaces in the text match literally and never raise", function()
    searchState({ items = {
        [2011] = { name = "Fire%Hood", quality = 2, bindType = 2 }, [2012] = { name = "Owl Mask", quality = 2, bindType = 2 },
        [2021] = { name = "Cap (Red)", quality = 2, bindType = 2 }, [2031] = { name = "Wool-Cap", quality = 2, bindType = 2 },
        [2041] = { name = "Hood [II]", quality = 2, bindType = 2 } } })
    local cases = { { "%", "201" }, { "(", "202" }, { "-", "203" }, { "[", "204" }, { "%a", "" }, { "%", "201" },
        { " (red", "202" }, { "red) ", "" }, { "fire%h", "201" }, { " ", "201,202,204" }, { "[ii]", "204" },
        { "owl mask ", "" }, { ".", "" }, { "^", "" }, { "$", "" } }
    for _, case in ipairs(cases) do
        local ok, err = pcall(TC.BrowserState.SetSearch, case[1])
        check(ok, "SetSearch(" .. case[1] .. ") raised: " .. tostring(err))
        equal(shownIDs(), case[2], "text '" .. case[1] .. "'")
    end
end)

---------------------------------------------------------------- Fixes after the in-game check of step 6 (TC-32)

-- Head's listings are 1001 to 1005, all collected, so a finished scan of
-- For sale finds nothing to show, unless extra adds an uncollected one; pages
-- of 2 keep the scan running a while.
local function collectedOnly(extra)
    local prices = { [1001] = 100, [1002] = 110, [1003] = 120, [1004] = 130, [1005] = 140 }
    for id, price in pairs(extra or {}) do prices[id] = price end
    local c = scanState(prices)
    c.ah.pageSize = 2
    return c
end

test("fix2 F1: a scan running with a search text that matches nothing shows placeholders and no empty state; the scan ends: the Search empty state, no tile", function()
    local c = collectedOnly({ [1010] = 50 })
    sweep()
    TC.BrowserState.SetSearch("zzz")
    c.advance(0.26)
    local v = TC.BrowserState.View()
    equal(v.status, "Scanning Head", "status")
    equal(v.empty, nil, "no empty state while the scan runs")
    equal(#v.tiles, 24, "placeholders fill the page")
    for _, tile in ipairs(v.tiles) do check(tile.placeholder, "only placeholders") end
    c.advance(30)
    v = TC.BrowserState.View()
    check(v.empty, "an empty state after the scan")
    equal(v.empty.title, "No matches", "title")
    equal(v.empty.button, "Clear search", "the Search empty state")
    equal(#v.tiles, 0, "no tile beside the empty state")
end)

test("fix2 F1: without a search text the same scan ends in Nothing for sale, with no tile and no placeholder", function()
    local c = collectedOnly()
    sweep()
    c.advance(0.26)
    local v = TC.BrowserState.View()
    equal(v.empty, nil, "no empty state while the scan runs")
    equal(#v.tiles, 24, "placeholders while it runs")
    c.advance(30)
    v = TC.BrowserState.View()
    check(v.empty, "an empty state after the scan")
    equal(v.empty.title, "Nothing for sale", "title")
    equal(#v.tiles, 0, "no tile beside the empty state")
end)

test("fix2 F2: every placeholder of a page is framed with the same camera", function()
    local c, tabs = visitTwice({ appearances = Fake.appearances(370, 5) })
    -- every appearance has its own camera, so tiles last used differ
    C_TransmogCollection.GetAppearanceCameraID = function(id) return 100 + id % 7 end
    c.ah.pageSize = 2
    for id = 1010, 1050, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local before = {}
    for i = 3, 24 do before[frames[i].model.uiCamera or 0] = true end
    local distinct = 0
    for _ in pairs(before) do distinct = distinct + 1 end
    check(distinct > 1, "the tiles differ in camera before the scan, got " .. distinct)
    -- ledger (slice B): the sweep toggle is the funnel's sweep choices
    panelSweep(c)
    c.advance(0.26)
    local cameras, n = {}, 0
    for _, frame in ipairs(frames) do
        if visible(frame.bar) then
            n = n + 1
            check(visible(frame.model), "a placeholder's figure is shown")
            cameras[frame.model.uiCamera or 0] = true
        end
    end
    equal(n, 22, "placeholders")
    local kinds = 0
    for camera in pairs(cameras) do kinds = kinds + 1; check(camera ~= 0, "a camera was applied") end
    equal(kinds, 1, "cameras among the placeholders")
end)

test("fix2 F3: the zoom is a value of the slot table: Back 1.236, every other slot none", function()
    equal(TC.Slots.back.zoom, 1.236, "Back's zoom")
    for _, slot in ipairs(TC.Slots) do
        if slot.key ~= "back" then equal(slot.zoom, nil, slot.key .. " has no zoom") end
    end
end)

test("fix2 F3: a Back tile gets 1.236; a Head and a Feet tile get 1", function()
    local apps = Fake.appearances(370, 5)
    for _, a in ipairs(Fake.appearances(10, 0, CAT.Feet, 2000)) do apps[#apps + 1] = a end
    for _, a in ipairs(Fake.appearances(10, 0, CAT.Back, 8000)) do apps[#apps + 1] = a end
    local c, tabs = visitTwice({ appearances = apps })
    tabs[1].scripts.OnClick(tabs[1])
    local frames, buttons = tileFrames(c), slotButtons(c)
    equal(frames[1].model.calls.SetCameraPosition, nil, "Head: the camera is not moved")
    buttons[11].scripts.OnClick(buttons[11])
    equal(frames[1].model.calls.SetCameraPosition, nil, "Feet: the camera is not moved")
    buttons[3].scripts.OnClick(buttons[3])
    local p = frames[1].model.calls.SetCameraPosition
    check(p and math.abs(p[1] - 4 * 1.236) < 1e-9, "Back: camera distance 4 x 1.236, got " .. tostring(p and p[1]))
end)

---------------------------------------------------------------- Buy and confirm (step 7, TC-33): state

test("buy state: a found row of a check list can be bought; checking and not-for-sale rows cannot", function()
    local c, tiles = checkState({ [1] = { 500, 700 } })
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    TC.BrowserState.CheckAgain()
    local v = TC.BrowserState.View()
    equal(v.list.state, "checking", "checking")
    for i, row in ipairs(v.list.rows) do equal(row.buy, nil, "no Buy on checking row " .. i) end
    c.advance(5)
    v = TC.BrowserState.View()
    equal(v.list.state, "found", "found")
    equal(#v.list.rows, 2, "two item variants")
    for i, row in ipairs(v.list.rows) do
        check(row.buy, "Buy on found row " .. i)
        equal(row.buy.enabled, true, "Buy enabled on found row " .. i)
    end
    click(tiles[2])
    c.advance(5)
    click(tiles[2])
    v = TC.BrowserState.View()
    equal(v.list.state, "not for sale", "not for sale")
    for i, row in ipairs(v.list.rows) do equal(row.buy, nil, "no Buy on a not-for-sale row " .. i) end
    equal(#c.ah.searches, 0, "searches")
    equal(#c.ah.bids, 0, "bids")
end)

test("buy state: a found row of a scan list can be bought; while a read runs its Buy is off", function()
    local c = scanState(SAMPLE)
    sweep()
    c.advance(10)
    local v = TC.BrowserState.View()
    TC.BrowserState.ClickTile(v.tiles[1].appearance)
    v = TC.BrowserState.View()
    equal(v.list.state, "found", "a list from the scan")
    check(v.list.rows[1].buy, "Buy on a scan row")
    equal(v.list.rows[1].buy.enabled, true, "Buy enabled")
    TC.BrowserState.ScanAgain()
    v = TC.BrowserState.View()
    check(v.list.rows[1].buy, "Buy shown while the scan runs")
    equal(v.list.rows[1].buy.enabled, false, "Buy off while the scan runs")
    c.advance(10)
    TC.BrowserState.CheckAgain()
    equal(TC.BrowserState.View().list.state, "checking", "checking")
    c.advance(10)
    equal(TC.BrowserState.View().list.rows[1].buy.enabled, true, "Buy on again once the reads ended")
    equal(#c.ah.searches, 0, "searches")
    equal(#c.ah.bids, 0, "bids")
end)

test("buy state: without a buy call of the client the rows have no Buy", function()
    for _, opts in ipairs({ { noAuction = { "PlaceBid" } }, { noAuction = { "SendSearchQuery" } }, { noMoney = true } }) do
        local c, tiles = checkState({ [1] = { 500 } }, opts)
        click(tiles[1])
        c.advance(5)
        click(tiles[1])
        local v = TC.BrowserState.View()
        equal(v.list.state, "found", "found")
        equal(v.list.rows[1].buy, nil, "no Buy")
    end
end)

---------------------------------------------------------------- Buy and confirm (step 7, TC-33): whole

-- Appearance 1 with one item, Willow Boots (501, bind on equip unless
-- bindType says otherwise), listed at 5s; appearance 2 with item 601. The
-- tab is open and appearance 1's list found. results: the search results of
-- item variant 501:0 (default one auction, id 7, at 5s).
local function buyWhole(opts)
    opts = opts or {}
    local base = { appearances = { { id = 1, uiOrder = 2, sources = { 11 }, classes = { [9] = true } },
            { id = 2, uiOrder = 1, sources = { 21 }, classes = { [9] = true } } },
        sourceItems = { [11] = 501, [21] = 601 },
        items = { [501] = { name = "Willow Boots", quality = 2, bindType = opts.bindType or 2, subType = "Cloth" },
            [601] = { name = "Ivy Boots", quality = 2, bindType = 2, subType = "Cloth" } } }
    for k, v in pairs(opts.client or {}) do base[k] = v end
    local c, tabs = visitTwice(base)
    c.ah.listings = { listing("Willow Boots", 501, opts.listed or 500), listing("Ivy Boots", 601, 900) }
    c.ah.searchListings["501:0"] = opts.results or { auction(7, opts.listed or 500) }
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    c.click(frames[1].button)
    c.advance(1)
    -- the check ended; a second click opens the kept result
    c.click(frames[1].button)
    c.tabs, c.frames = tabs, frames
    return c
end
local function dialogOf(c)
    return find(c, function(w) return w.buyButton ~= nil end)
end
local function rowBuy(c, n)
    local list = itemListFrame(c)
    local buttons = findAll(c, function(w) return w.kind == "Button" and w.text == "Buy" and under(w, list) end)
    return buttons[n or 1]
end
local function inDialog(c, text)
    local d = dialogOf(c)
    return d ~= nil and find(c, function(w) return w.text == text and under(w, d) and visible(w) end) ~= nil
end
local function dialogShown(c)
    local d = dialogOf(c)
    return d ~= nil and visible(d)
end
-- "Buying": the dark overlay over the dialog, with its spinner or the word.
local function buyingShown(c)
    local d = dialogOf(c)
    return d ~= nil and visible(d.overlay) and (d.spinner ~= nil or inDialog(c, "Buying"))
end
-- Row Buy, then the search's answer and the client ready again (the key
-- info at 12 ms, the answer 0.25 s and the throttle 0.3 s after the send).
local function openDialog(c)
    check(c.click(rowBuy(c)), "the row's Buy took the click")
    c.advance(0.6)
end

test("buy whole: one row Buy opens the dialog with the name and Finding, makes one search, then shows the price", function()
    local c = buyWhole()
    local button = rowBuy(c)
    check(button and visible(button) and button:IsEnabled(), "a shown, enabled Buy in the found row")
    local browses = #c.ah.sends
    c.click(button)
    check(dialogShown(c), "the dialog is open")
    check(inDialog(c, "Willow Boots"), "the variant's name")
    check(inDialog(c, "Finding the cheapest auction"), "Finding")
    check(not (dialogOf(c).buyButton.shown and dialogOf(c).buyButton:IsEnabled()), "no live Buy before the answer")
    c.advance(0.6)
    equal(#c.ah.searches, 1, "searches")
    check(inDialog(c, "5s"), "the price of the auction")
    check(inDialog(c, "Cancel"), "Cancel")
    check(visible(dialogOf(c).buyButton) and dialogOf(c).buyButton:IsEnabled(), "Buy on")
    equal(#c.ah.sends, browses, "no browse")
    equal(#c.ah.bids, 0, "bids")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("buy whole: the happy path makes exactly one search, one PlaceBid and then one check", function()
    local c = buyWhole()
    local browses = #c.ah.sends
    openDialog(c)
    local d = dialogOf(c)
    c.click(d.buyButton)
    equal(#c.ah.bids, 1, "bids")
    equal(c.ah.bids[1].auctionID, 7, "the auction id")
    equal(c.ah.bids[1].amount, 500, "the amount")
    check(buyingShown(c), "Buying")
    equal(d.buyButton:IsEnabled(), false, "Buy off while buying")
    equal(d.closeButton:IsEnabled(), false, "Cancel off while buying")
    equal(#c.ah.sends, browses, "no check before the outcome")
    c.advance(0.25)
    check(not dialogShown(c), "the dialog closed on completion")
    c.advance(5)
    equal(#c.ah.searches, 1, "searches")
    equal(#c.ah.bids, 1, "bids")
    equal(#c.ah.sends, browses + 1, "the check ran again: one browse for its one name")
    equal(TC.BrowserState.View().list.state, "found", "the list after the new check")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("buy safety 1: PlaceBid is called in one place only, inside the dialog Buy button's click", function()
    -- in the source: one call in the addon, in TC_Buy.lua
    local calls, files = {}, {}
    for line in io.lines(repo .. "/TransmogChecker.toc") do
        line = line:gsub("\r", ""):gsub("\\", "/")
        if line ~= "" and line:sub(1, 2) ~= "##" then files[#files + 1] = line end
    end
    for _, file in ipairs(files) do
        local n = 0
        for line in io.lines(repo .. "/" .. file) do
            n = n + 1
            local code = line:gsub("%-%-.*$", "")
            if code:find("PlaceBid%s*%(") then calls[#calls + 1] = file .. ":" .. n end
        end
    end
    equal(#calls, 1, "PlaceBid calls in the source (" .. table.concat(calls, ", ") .. ")")
    check(calls[1]:find("^TC/Browser/TC_Buy.lua:"), "the call is in TC_Buy.lua, got " .. calls[1])
    -- in use: every event, timer and outcome without the click places nothing
    local c = buyWhole()
    openDialog(c)
    for _, event in ipairs({ "AUCTION_HOUSE_PURCHASE_COMPLETED", "AUCTION_HOUSE_SHOW_ERROR", "ITEM_SEARCH_RESULTS_UPDATED",
        "AUCTION_HOUSE_THROTTLED_SYSTEM_READY", "ITEM_KEY_ITEM_INFO_RECEIVED", "TRANSMOG_COLLECTION_UPDATED" }) do
        c.fire(event, 7)
    end
    c.advance(60)
    equal(#c.ah.bids, 0, "bids without the click")
    -- the click: the call is made inside it, from the dialog's Buy button
    c.click(dialogOf(c).buyButton)
    c.advance(10)
    equal(#c.ah.bids, 1, "bids after the click")
    equal(c.ah.bids[1].inClick, true, "PlaceBid inside the click")
    equal(c.ah.bids[1].button, dialogOf(c).buyButton, "inside the dialog's Buy button's click")
end)

test("buy safety 2: one click places at most one PlaceBid; a second click, a double click or a direct call place nothing", function()
    local c = buyWhole()
    c.ah.bidOutcome = "silent"
    openDialog(c)
    local d = dialogOf(c)
    c.click(d.buyButton)
    c.click(d.buyButton)
    c.click(d.buyButton, "LeftButton")
    -- even a click handler run on a disabled button (Enter held, a stray
    -- script) places nothing
    d.buyButton.scripts.OnClick(d.buyButton, "LeftButton", false)
    d.buyButton.scripts.OnClick(d.buyButton, "LeftButton", true)
    equal(#c.ah.bids, 1, "bids while buying")
    equal(d.buyButton:IsEnabled(), false, "Buy off until the outcome")
    equal(d.closeButton:IsEnabled(), false, "Cancel off until the outcome")
    -- Enter held down: passed on, places nothing
    for _ = 1, 3 do check(c.key("ENTER").passed, "Enter passed on") end
    equal(#c.ah.bids, 1, "bids after Enter")
    c.advance(6)
    check(inDialog(c, "The purchase did not go through."), "failed after 5 s")
    d.buyButton.scripts.OnClick(d.buyButton, "LeftButton", false)
    c.click(d.buyButton)
    equal(#c.ah.bids, 1, "bids after the outcome")
end)

test("buy safety 3: the amount and id are the chosen result's, the price shown is that number; nil, 0 or no id keep Buy off", function()
    -- the list says 1g 20s; the auction the search found costs 1g 23s 45c
    local c = buyWhole({ listed = 12000, results = { auction(70, 12345) } })
    openDialog(c)
    check(inDialog(c, "1g 23s 45c"), "the price in full, the search's")
    c.click(dialogOf(c).buyButton)
    equal(c.ah.bids[1].auctionID, 70, "auction id")
    equal(c.ah.bids[1].amount, 12345, "amount, to the copper")
    for _, results in ipairs({ { auction(7, nil) }, { auction(7, 0) }, { auction(nil, 500) },
        { auction(7, nil), auction(8, 0), auction(nil, 300) } }) do
        c = buyWhole({ results = results })
        openDialog(c)
        local d = dialogOf(c)
        check(not (d.buyButton.shown and d.buyButton:IsEnabled()), "Buy off")
        check(inDialog(c, "This item is no longer for sale."), "nothing to buy")
        d.buyButton.scripts.OnClick(d.buyButton)
        c.click(d.buyButton)
        equal(#c.ah.bids, 0, "bids")
    end
end)

test("buy: the lowest buyout is chosen by comparing, not by position; a result without a buyout is skipped", function()
    local c = buyWhole({ results = { auction(9, 900), auction(8, nil), auction(7, 300), auction(6, 500) } })
    openDialog(c)
    check(inDialog(c, "3s"), "the lowest price")
    c.click(dialogOf(c).buyButton)
    equal(c.ah.bids[1].auctionID, 7, "the cheapest auction")
    equal(c.ah.bids[1].amount, 300, "its buyout")
end)

test("buy safety 4: never the player's own auction", function()
    local c = buyWhole({ results = { auction(5, 100, { containsOwnerItem = true }), auction(7, 500) } })
    openDialog(c)
    check(inDialog(c, "5s"), "the own cheaper auction skipped")
    c.click(dialogOf(c).buyButton)
    equal(c.ah.bids[1].auctionID, 7, "not the own auction")
    c = buyWhole({ results = { auction(5, 100, { containsOwnerItem = true }) } })
    openDialog(c)
    check(inDialog(c, "This item is no longer for sale."), "only the own auction: nothing to buy")
    c.click(dialogOf(c).buyButton)
    equal(#c.ah.bids, 0, "bids")
end)

test("buy safety 5: Cancel, Escape, leaving the tab, closing the window, a failed or empty search end with no PlaceBid", function()
    local ways = {
        cancel = function(c) c.click(dialogOf(c).closeButton) end,
        escape = function(c)
            equal(c.key("ESCAPE").passed, false, "Escape taken by the dialog")
            check(AuctionHouseFrame:IsShown(), "the auction window stays open")
        end,
        leave = function(c) selectBuy(); c.tabs[1].frameRef:Hide() end,
        close = function(c) c.closeAuction() end,
    }
    for name, way in pairs(ways) do
        for _, early in ipairs({ true, false }) do
            local c = buyWhole()
            c.click(rowBuy(c))
            if not early then c.advance(0.6) end
            way(c)
            check(not dialogShown(c), name .. ": the dialog closed")
            c.advance(30)
            equal(#c.ah.bids, 0, name .. ": bids")
            -- the item list asked the key info already, so the search went
            -- out in the row click; early, it was dropped before its answer
            equal(#c.ah.searches, 1, name .. ": searches")
        end
    end
    -- a search that is never answered fails after 5 s and reads nothing more
    local c = buyWhole()
    c.ah.silent = true
    local browses = #c.ah.sends
    c.click(rowBuy(c))
    c.advance(4.9)
    check(inDialog(c, "Finding the cheapest auction"), "still finding before 5 s")
    c.advance(0.2)
    check(inDialog(c, "The purchase did not go through."), "a failed search")
    check(inDialog(c, "Close"), "Close")
    c.click(dialogOf(c).buyButton)
    c.advance(10)
    equal(#c.ah.bids, 0, "bids after a failed search")
    equal(#c.ah.searches, 1, "one search")
    equal(#c.ah.sends, browses, "no check after a failed search")
    -- a search that finds nothing: gone, and the check runs again
    c = buyWhole({ results = {} })
    local browses = #c.ah.sends
    openDialog(c)
    check(inDialog(c, "This item is no longer for sale."), "gone")
    check(inDialog(c, "Close"), "Close")
    c.advance(5)
    equal(#c.ah.sends, browses + 1, "the check ran again")
    c.click(dialogOf(c).closeButton)
    check(not dialogShown(c), "closed")
    equal(#c.ah.bids, 0, "bids after gone")
end)

test("buy safety 6: the dialog's Buy is on only when answered, chosen, affordable, the queue idle and the client ready", function()
    -- not answered yet
    local c = buyWhole()
    c.click(rowBuy(c))
    local d = dialogOf(c)
    check(not (d.buyButton.shown and d.buyButton:IsEnabled()), "no live Buy before the answer")
    d.buyButton.scripts.OnClick(d.buyButton)
    equal(#c.ah.bids, 0, "bids before the answer")
    -- not enough money
    c = buyWhole()
    c.money = 499
    openDialog(c)
    d = dialogOf(c)
    check(inDialog(c, "5s"), "the price")
    check(find(c, function(w) return w.text and w.text:find("You do not have enough money.", 1, true) and under(w, d) end),
        "the money line")
    equal(d.buyButton:IsEnabled(), false, "Buy off without the money")
    equal(c.click(d.buyButton), false, "a disabled Buy takes no click")
    d.buyButton.scripts.OnClick(d.buyButton)
    equal(#c.ah.bids, 0, "bids without the money")
    -- The conditions are kept current outside the click (2026-11-25): each
    -- one off and on again, by its event and by the 0.2 s poll alone.
    local function off(what)
        equal(d.buyButton:IsEnabled(), false, "Buy off: " .. what)
        equal(c.click(d.buyButton), false, "no click taken: " .. what)
        d.buyButton.scripts.OnClick(d.buyButton)
        equal(#c.ah.bids, 0, "bids: " .. what)
    end
    local function on(what) equal(d.buyButton:IsEnabled(), true, "Buy on: " .. what) end
    c = buyWhole()
    openDialog(c)
    d = dialogOf(c)
    on("answered, affordable, idle, ready")
    -- money, by PLAYER_MONEY at once
    c.money = 499
    c.fire("PLAYER_MONEY")
    off("money short, by the event")
    c.money = 500
    c.fire("PLAYER_MONEY")
    on("money back, by the event")
    -- money, by the poll
    c.money = 499
    c.advance(0.21)
    off("money short, by the poll")
    c.money = 100 * 10000
    c.advance(0.21)
    on("money back, by the poll")
    -- the client not ready, by the poll; ready again by its event at once
    c.ah.ready = false
    c.advance(0.21)
    off("client not ready, by the poll")
    c.ah.ready = true
    c.fire("AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
    on("client ready, by the event")
    c.ah.ready = false
    c.advance(0.21)
    off("client not ready again")
    c.ah.ready = true
    c.advance(0.21)
    on("client ready, by the poll")
    -- the queue busy and idle again, by the poll
    TC.AuctionQueue.Browse({ searchString = "x", sorts = {}, filters = {} }, 1, { done = function() end, failed = function() end })
    c.advance(0.21)
    off("queue busy")
    c.advance(2)
    on("queue idle again")
    check(c.click(d.buyButton), "the click taken once every condition holds")
    equal(#c.ah.bids, 1, "bids once every condition holds")
end)

-- The dialog's poll: the 0.2 s ticker made when the dialog offers the auction.
local function dialogPoll(c)
    local poll
    for _, t in ipairs(c.tickers) do if t.seconds == 0.2 then poll = t end end
    return poll
end
test("buy safety 6: the 0.2 s poll runs only while the dialog offers the auction", function()
    local ways = {
        buy = function(c) c.click(dialogOf(c).buyButton) end,
        cancel = function(c) c.click(dialogOf(c).closeButton) end,
        escape = function(c) c.key("ESCAPE") end,
        leave = function(c) selectBuy(); c.tabs[1].frameRef:Hide() end,
        close = function(c) c.closeAuction() end,
    }
    for name, way in pairs(ways) do
        local c = buyWhole()
        c.ah.bidOutcome = "silent"
        c.click(rowBuy(c))
        equal(dialogPoll(c), nil, name .. ": no poll while finding")
        c.advance(0.6)
        local poll = dialogPoll(c)
        check(poll and not poll.cancelled, name .. ": the poll runs while the auction is offered")
        way(c)
        check(poll.cancelled, name .. ": the poll stopped")
        local runs = poll.runs
        c.advance(10)
        equal(poll.runs, runs, name .. ": no run after")
    end
    -- nothing to buy: no poll at all
    local c = buyWhole({ results = {} })
    openDialog(c)
    equal(dialogPoll(c), nil, "gone: no poll")
end)

test("buy order: the confirm click calls PlaceBid before any other call (blocked otherwise, 2026-11-25)", function()
    for _, outcome in ipairs({ "completed", "error", "silent" }) do
        local c = buyWhole()
        c.ah.bidOutcome = outcome
        openDialog(c)
        c.money = 400 * 10000
        c.fire("PLAYER_MONEY")
        c.advance(1)
        check(c.click(dialogOf(c).buyButton), outcome .. ": the click taken")
        equal(#c.ah.bids, 1, outcome .. ": bids")
        local before = c.ah.bids[1].before or { "(no trace)" }
        equal(#before, 0, outcome .. ": calls before PlaceBid in the click: " .. table.concat(before, ", "))
        check(buyingShown(c), outcome .. ": Buying drawn after the call")
        equal(dialogOf(c).buyButton:IsEnabled(), false, outcome .. ": Buy off after the call")
    end
end)

test("buy order: money falling below the price after Buy came on: off within a poll; a click in between bids once and fails", function()
    -- off within one poll tick
    local c = buyWhole()
    openDialog(c)
    local d = dialogOf(c)
    equal(d.buyButton:IsEnabled(), true, "Buy on")
    c.money = 100
    c.advance(0.21)
    equal(d.buyButton:IsEnabled(), false, "Buy off within a poll")
    equal(c.click(d.buyButton), false, "no click taken")
    equal(#c.ah.bids, 0, "bids")
    -- a click before the tick: the bid goes out; the server refuses it (the
    -- dialog looks again and offers the auction it finds, which the player
    -- cannot afford), or nothing comes and the limit ends it
    for _, outcome in ipairs({ "error", "silent" }) do
        c = buyWhole()
        c.ah.bidOutcome = outcome
        local browses = #c.ah.sends
        openDialog(c)
        d = dialogOf(c)
        c.money = 100
        check(c.click(d.buyButton), outcome .. ": the click between the drop and the tick taken")
        equal(#c.ah.bids, 1, outcome .. ": one bid")
        c.click(d.buyButton)
        d.buyButton.scripts.OnClick(d.buyButton)
        if outcome == "error" then
            c.advance(2)
            check(inDialog(c, "That auction was sold. Another is for sale at the same price:"), "error: offered again")
            equal(d.buyButton:IsEnabled(), false, "error: Buy off without the money")
            equal(c.click(d.buyButton), false, "error: no click taken")
            c.click(d.closeButton)
        else
            c.advance(5.1)
            check(inDialog(c, "The purchase did not go through."), outcome .. ": did not go through")
        end
        c.advance(5)
        equal(#c.ah.sends, browses + 1, outcome .. ": one check")
        c.click(d.buyButton)
        c.advance(5)
        equal(#c.ah.bids, 1, outcome .. ": no second bid")
        equal(#c.ah.sends, browses + 1, outcome .. ": still one check")
    end
end)

test("buy order: a PlaceBid that raises in the click still ends the flow by the limit; a later Start works", function()
    for _, way in ipairs({ "wait", "cancel" }) do
        local c = buyWhole()
        c.ah.bidOutcome = "silent"
        openDialog(c)
        local d = dialogOf(c)
        c.ah.bidRaises = true
        pcall(c.click, d.buyButton)
        equal(#c.ah.bids, 1, way .. ": bids")
        if way == "cancel" then
            c.click(d.closeButton)
            check(not dialogShown(c), "cancel: the dialog closed")
        else
            c.advance(0.21)
            check(buyingShown(c), "wait: settled as Buying by the poll")
            check(dialogPoll(c).cancelled, "wait: the poll stopped")
        end
        c.click(d.buyButton)
        equal(#c.ah.bids, 1, way .. ": no second bid")
        c.advance(5.5)
        if way == "wait" then
            check(inDialog(c, "The purchase did not go through."), "wait: the limit ended it")
            c.click(d.closeButton)
        end
        c.advance(5)
        check(c.click(rowBuy(c)), way .. ": the row's Buy took the click")
        check(dialogShown(c), way .. ": a later Start opens the dialog")
        c.advance(2)
        check(inDialog(c, "5s"), way .. ": and offers the auction")
        equal(#c.ah.bids, 1, way .. ": bids")
    end
end)

test("buy safety 7: the tab, lists, scans and checks make no search and no PlaceBid; one row click makes one search", function()
    local c, tabs = visitTwice()
    for id = 1010, 1030, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    c.click(frames[1].button)
    c.advance(5)
    TC.BrowserState.CheckAgain()
    c.advance(5)
    -- ledger (slice B): the sweep toggle is the funnel's sweep choices
    panelSweep(c)
    c.advance(10)
    local v = TC.BrowserState.View()
    TC.BrowserState.ClickTile(v.tiles[1].appearance)
    c.advance(5)
    selectBuy()
    tabs[1].frameRef:Hide()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(10)
    equal(#c.ah.searches, 0, "searches")
    equal(#c.ah.bids, 0, "bids")
    check(rowBuy(c) and visible(rowBuy(c)), "a found row of the scan's list offers Buy")
    c.click(rowBuy(c))
    c.advance(10)
    equal(#c.ah.searches, 1, "one search for one row click")
    equal(#c.ah.bids, 0, "bids")
end)

test("buy whole: a found row in a list from a check and from a scan has a Buy button; other rows have none", function()
    local c = buyWhole()
    check(rowBuy(c) and visible(rowBuy(c)), "found row of a check")
    local list = itemListFrame(c)
    TC.BrowserState.CheckAgain()
    local shown = findAll(c, function(w) return w.kind == "Button" and w.text == "Buy" and under(w, list) and visible(w) end)
    equal(#shown, 0, "no Buy while checking")
    c.advance(5)
    c.ah.listings = {}
    c.click(c.frames[2].button)
    c.advance(5)
    c.click(c.frames[2].button)
    equal(TC.BrowserState.View().list.state, "not for sale", "not for sale")
    shown = findAll(c, function(w) return w.kind == "Button" and w.text == "Buy" and under(w, list) and visible(w) end)
    equal(#shown, 0, "no Buy on a not-for-sale list")
end)

test("buy: the price changed line, and the bind-on-equip hint only for such an item", function()
    local hint = "This item binds when equipped. Its appearance is collected when you equip it or sell it to a vendor."
    local function lines(c)
        local d, out = dialogOf(c), {}
        for _, t in ipairs({ d.changedText, d.hintText, d.moneyText }) do
            if visible(t) then out[#out + 1] = t.text end
        end
        return table.concat(out, "\n")
    end
    local c = buyWhole({ results = { auction(7, 650) } })
    openDialog(c)
    check(lines(c):find("The price changed since the check.", 1, true), "price changed, got " .. lines(c))
    check(lines(c):find(hint, 1, true), "the hint for a bind-on-equip item")
    check(inDialog(c, "6s 50c"), "the search's price, not the list's")
    c = buyWhole({ bindType = 0 })
    openDialog(c)
    equal(lines(c), "", "no line for an unchanged price and an item that does not bind")
end)

-- (The client's error now looks again: the "buy re-offer" tests.)
test("buy: no outcome in 5 s reads The purchase did not go through. and the check runs again", function()
    for _, outcome in ipairs({ "silent" }) do
        local c = buyWhole()
        c.ah.bidOutcome = outcome
        local browses = #c.ah.sends
        openDialog(c)
        c.click(dialogOf(c).buyButton)
        c.advance(outcome == "error" and 0.25 or 4.9)
        if outcome == "silent" then
            check(buyingShown(c), "still Buying before 5 s")
            c.advance(0.2)
        end
        check(inDialog(c, "The purchase did not go through."), outcome .. ": failed")
        check(inDialog(c, "Close"), outcome .. ": Close")
        c.advance(5)
        equal(#c.ah.sends, browses + 1, outcome .. ": the check ran again")
        c.click(dialogOf(c).closeButton)
        check(not dialogShown(c), outcome .. ": closed")
        equal(#c.ah.bids, 1, outcome .. ": bids")
    end
end)

test("buy: a completion for another auction id does not finish ours", function()
    local c = buyWhole()
    c.ah.bidOutcome = "other"
    local browses = #c.ah.sends
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(1)
    check(buyingShown(c), "still Buying")
    equal(#c.ah.sends, browses, "no check yet")
    c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 7)
    check(not dialogShown(c), "ours finishes it")
    c.advance(5)
    equal(#c.ah.sends, browses + 1, "the check ran again")
end)

test("buy: while the dialog is open the browser starts no read; it does once the dialog is closed", function()
    local c = buyWhole()
    local browses = #c.ah.sends
    openDialog(c)
    TC.BrowserState.CheckAgain()
    TC.BrowserState.ClickTile(TC.BrowserState.View().tiles[2].appearance)
    sweep()
    TC.BrowserState.ScanAgain()
    TC.BrowserState.BuyRow(1)
    c.advance(10)
    equal(#c.ah.sends, browses, "browses while the dialog is open")
    equal(#c.ah.searches, 1, "searches while the dialog is open")
    check(dialogShown(c), "the dialog stays")
    c.click(dialogOf(c).closeButton)
    TC.BrowserState.CheckAgain()
    c.advance(5)
    equal(#c.ah.sends, browses + 1, "a check once the dialog is closed")
    equal(#c.ah.bids, 0, "bids")
end)

test("buy whole: a client without a buy call has no Buy buttons and no error", function()
    for _, missing in ipairs({ "PlaceBid", "SendSearchQuery", "GetItemSearchResultInfo" }) do
        local c = buyWhole({ client = { noAuction = { missing } } })
        equal(TC.BrowserState.View().list.state, "found", missing .. ": found")
        check(not rowBuy(c) or not visible(rowBuy(c)), missing .. ": no Buy button")
        equal(#c.errors, 0, missing .. ": errors")
    end
end)

---------------------------------------------------------------- Buy: fixes after QA

test("buy fix F1: Escape closes the dialog and is not passed on; other keys are; no game menu Escape handler", function()
    local c = buyWhole()
    openDialog(c)
    equal(#c.escHandlers, 0, "RegisterGameMenuEscHandler calls")
    local d = dialogOf(c)
    local k = c.key("W")
    equal(k.frame, d, "the dialog gets the key")
    equal(k.passed, true, "another key is passed on")
    check(dialogShown(c), "the dialog stays on another key")
    k = c.key("ESCAPE")
    equal(k.frame, d, "the dialog gets Escape")
    equal(k.passed, false, "Escape is not passed on")
    check(not dialogShown(c), "Escape closed the dialog")
    check(AuctionHouseFrame:IsShown(), "the auction window stays open")
    c.advance(30)
    equal(#c.ah.bids, 0, "bids")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
    -- in combat the key is left alone: Escape goes on and closes the window,
    -- which closes the dialog
    c = buyWhole()
    openDialog(c)
    c.combat = true
    k = c.key("ESCAPE")
    equal(k.passed, true, "in combat Escape is passed on")
    check(not AuctionHouseFrame:IsShown(), "in combat Escape closed the auction window")
    check(not dialogShown(c), "and the dialog")
    c.advance(30)
    equal(#c.ah.bids, 0, "bids in combat")
    equal(#c.misuse, 0, "misuse of the fake in combat: " .. table.concat(c.misuse, "; "))
end)

test("buy fix F2: an auction of the player's account is never chosen", function()
    local c = buyWhole({ results = { auction(5, 100, { containsAccountItem = true }), auction(7, 500) } })
    openDialog(c)
    check(inDialog(c, "5s"), "the account's cheaper auction skipped")
    c.click(dialogOf(c).buyButton)
    equal(c.ah.bids[1].auctionID, 7, "the next one")
    c = buyWhole({ results = { auction(5, 100, { containsAccountItem = true }),
        auction(6, 200, { containsAccountItem = true, containsOwnerItem = true }) } })
    openDialog(c)
    check(inDialog(c, "This item is no longer for sale."), "only the account's auctions: gone")
    c.click(dialogOf(c).buyButton)
    c.advance(10)
    equal(#c.ah.bids, 0, "bids")
end)

test("queue fix F3: a new search of an item key waits 1 s after its last send; the repeated answer is not taken for it", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    c.ah.searchListings["501:0"] = { auction(7, 500) }
    local start = c.now
    local r1 = queueSearch()
    c.advance(0.26)
    equal(r1.done, 1, "the first search answered")
    TC.AuctionQueue.CancelAll()
    c.advance(0.05)
    local r2 = { done = 0, failed = 0 }
    TC.AuctionQueue.Search(KEY, {
        done = function() r2.done, r2.at = r2.done + 1, c.now end,
        failed = function() r2.failed = r2.failed + 1 end,
    })
    equal(#c.ah.searches, 1, "not sent at +0.31 s")
    -- the repeat of the first answer comes at +0.55 s
    c.advance(0.26)
    equal(r2.done + r2.failed, 0, "the repeat is not the second search's answer")
    c.advance(0.42)
    equal(#c.ah.searches, 1, "not sent before +1.0 s")
    -- since the second round (F4) the wait also counts from the repeat at
    -- +0.55 s: sent from +1.55 s on
    c.advance(0.6)
    equal(#c.ah.searches, 2, "sent after +1.55 s")
    local sentAt = c.ah.searches[2].at
    check(sentAt - start >= 1.55 - 1e-9, "sent 1 s or more after the repeat, got " .. (sentAt - start))
    c.advance(0.3)
    equal(r2.done, 1, "answered")
    check(r2.at >= sentAt + c.ah.answerDelay, "by its own answer")
    c.advance(5)
    equal(r2.done + r2.failed, 1, "answered once")
end)

test("buy fix F4: Escape while buying changes nothing; the outcome then closes the dialog and one check runs", function()
    local c = buyWhole()
    c.ah.bidOutcome = "silent"
    local browses = #c.ah.sends
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    local k = c.key("ESCAPE")
    equal(k.passed, false, "Escape swallowed while buying")
    check(dialogShown(c), "the dialog stays")
    check(buyingShown(c), "still Buying")
    check(AuctionHouseFrame:IsShown(), "the auction window stays open")
    c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 7)
    check(not dialogShown(c), "the outcome closed the dialog")
    c.advance(5)
    equal(#c.ah.sends, browses + 1, "one check")
    equal(#c.ah.bids, 1, "bids")
    -- leaving the tab or closing the window while buying closes the dialog;
    -- the outcome then runs no check, the player is not on the tab
    for _, way in ipairs({ "leave", "close" }) do
        for _, outcome in ipairs({ "completed", "silent" }) do
            c = buyWhole()
            c.ah.bidOutcome = outcome
            browses = #c.ah.sends
            openDialog(c)
            c.click(dialogOf(c).buyButton)
            if way == "leave" then selectBuy(); c.tabs[1].frameRef:Hide() else c.closeAuction() end
            check(not dialogShown(c), way .. ", " .. outcome .. ": the dialog closed")
            c.advance(10)
            equal(#c.ah.sends, browses, way .. ", " .. outcome .. ": no check")
            equal(#c.ah.bids, 1, way .. ", " .. outcome .. ": bids")
            equal(#c.errors, 0, way .. ", " .. outcome .. ": errors")
        end
    end
end)

test("queue fix F5: a search the client drops every time is sent 3 times, then answers once as failed", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    c.ah.dropSearches = 1000
    local r = queueSearch()
    c.advance(10)
    equal(#c.ah.searches, 3, "sends")
    answeredOnce(r, "dropped")
    equal(r.failed, 1, "failed")
    check(tostring(r.reason):find("dropped", 1, true), "dropped in the reason, got " .. tostring(r.reason))
    equal(c.pendingTimers(), 0, "timers left running")
end)

test("buy fix F6: a draw that raises in Start still ends the flow; no PlaceBid", function()
    local c = buyWhole()
    c.qualityColorRaises = 1
    local errors = #c.errors
    pcall(c.click, rowBuy(c))
    c.advance(0.6)
    equal(#c.ah.searches, 1, "the search was sent")
    check(not dialogShown(c) or inDialog(c, "5s"), "answered or closed")
    check(not (dialogShown(c) and inDialog(c, "Finding the cheapest auction")), "not left in Finding")
    equal(#c.errors, errors + 1, "the error reported once")
    c.advance(30)
    equal(#c.ah.bids, 0, "bids")
end)

---------------------------------------------------------------- Buy: second round of fixes

-- Presses each key and checks that no frame kept it.
local function allPassed(c, keys, what)
    for _, key in ipairs(keys) do
        local k = c.key(key)
        equal(k.kept, false, what .. ": " .. key .. " kept")
    end
end

test("buy fix2 F1: a dialog shown in combat keeps no key; W, 1 and Escape go on, Escape closes the window", function()
    local c = buyWhole()
    c.enterCombat()
    openDialog(c)
    check(dialogShown(c), "the dialog is open")
    local d = dialogOf(c)
    equal(d:IsKeyboardEnabled(), false, "the dialog takes no keyboard in combat")
    allPassed(c, { "W", "1" }, "in combat")
    check(dialogShown(c), "the dialog stays on other keys")
    allPassed(c, { "ESCAPE" }, "in combat")
    check(not AuctionHouseFrame:IsShown(), "Escape went to the game and closed the auction window")
    check(not dialogShown(c), "and the dialog")
    c.advance(30)
    equal(#c.ah.bids, 0, "bids")
    equal(#c.kept, 0, "keys kept")
    equal(c.propagateInCombat, 0, "SetPropagateKeyboardInput calls in combat")
end)

test("buy fix2 F1: out of combat the dialog keeps only Escape, propagating from the moment it is shown", function()
    local c = buyWhole()
    c.click(rowBuy(c))
    local d = dialogOf(c)
    equal(d:IsKeyboardEnabled(), true, "the dialog takes the keyboard out of combat")
    equal(d.propagate, true, "propagation is on before any key")
    c.advance(0.6)
    allPassed(c, { "W", "1", "ENTER" }, "out of combat")
    local k = c.key("ESCAPE")
    equal(k.kept, true, "Escape kept")
    equal(k.frame, d, "by the dialog")
    check(not dialogShown(c), "Escape closed the dialog")
    check(AuctionHouseFrame:IsShown(), "the auction window stays open")
    equal(d:IsKeyboardEnabled(), false, "a hidden dialog gives the keyboard up")
    equal(#c.kept, 1, "keys kept")
    -- shown again after that Escape: out of combat W still goes on; in
    -- combat no key is kept
    c.advance(2)
    openDialog(c)
    check(dialogShown(c), "open again")
    allPassed(c, { "W" }, "again, out of combat")
    equal(c.key("ESCAPE").kept, true, "Escape closes it again")
    check(not dialogShown(c), "closed by Escape")
    c.advance(2)
    c.enterCombat()
    openDialog(c)
    check(dialogShown(c), "open in combat")
    allPassed(c, { "W", "1" }, "again, in combat")
    c.advance(30)
    equal(#c.ah.bids, 0, "bids")
    equal(c.propagateInCombat, 0, "SetPropagateKeyboardInput calls in combat")
end)

test("buy fix2 F1: combat starting while the dialog is shown releases the keyboard, also after combat ends", function()
    local c = buyWhole()
    openDialog(c)
    local d = dialogOf(c)
    c.key("ESCAPE")
    c.advance(2)
    openDialog(c)
    equal(d:IsKeyboardEnabled(), true, "out of combat the dialog has the keyboard")
    c.enterCombat()
    equal(d:IsKeyboardEnabled(), false, "combat released it")
    local k = c.key("W")
    equal(k.frame, nil, "no frame of the dialog gets W in combat")
    allPassed(c, { "W", "1" }, "combat started")
    c.leaveCombat()
    equal(d:IsKeyboardEnabled(), false, "not taken back when combat ends")
    allPassed(c, { "W" }, "after combat")
    check(dialogShown(c), "the dialog stays")
    -- a held buy: Buying, then combat; the outcome still ends it
    c = buyWhole()
    c.ah.bidOutcome = "silent"
    openDialog(c)
    d = dialogOf(c)
    c.click(d.buyButton)
    c.enterCombat()
    allPassed(c, { "W" }, "buying, in combat")
    c.advance(6)
    check(inDialog(c, "The purchase did not go through."), "the 5-second limit ended it")
    equal(#c.ah.bids, 1, "bids")
    equal(c.propagateInCombat, 0, "SetPropagateKeyboardInput calls in combat")
end)

test("buy fix2 F2: a draw that raises inside the Buy click: one PlaceBid, the flow ends, a later Start works", function()
    for _, outcome in ipairs({ "completed", "silent" }) do
        local c = buyWhole()
        c.ah.bidOutcome = outcome
        openDialog(c)
        local d = dialogOf(c)
        local errors = #c.errors
        c.qualityColorRaises = 1
        pcall(c.click, d.buyButton)
        equal(#c.ah.bids, 1, outcome .. ": bids from the click")
        equal(c.ah.bids[1].inClick, true, outcome .. ": inside the click")
        equal(#c.errors, errors + 1, outcome .. ": the error reported once")
        c.click(d.buyButton)
        d.buyButton.scripts.OnClick(d.buyButton, "LeftButton", false)
        equal(#c.ah.bids, 1, outcome .. ": no second PlaceBid")
        c.advance(6)
        if outcome == "completed" then
            check(not dialogShown(c), "completed: the outcome closed the dialog")
        else
            check(inDialog(c, "The purchase did not go through."), "silent: the 5-second limit ended it")
            c.click(d.closeButton)
        end
        c.advance(5)
        check(c.click(rowBuy(c)), outcome .. ": the row's Buy took the click")
        check(dialogShown(c), outcome .. ": a later Start opens the dialog")
        c.advance(2)
        equal(#c.ah.searches, 2, outcome .. ": the later Start searched")
        check(inDialog(c, "5s"), outcome .. ": and offers the auction")
        equal(#c.ah.bids, 1, outcome .. ": bids")
    end
end)

test("buy fix2 F3: Buy on a row while a placed bid's outcome is pending sends nothing; after the outcome it works", function()
    for _, outcome in ipairs({ "completed", "silent" }) do
        local c = buyWhole()
        c.ah.bidOutcome = "silent"
        openDialog(c)
        c.click(dialogOf(c).buyButton)
        equal(#c.ah.bids, 1, outcome .. ": bids")
        selectBuy()
        c.tabs[1].frameRef:Hide()
        check(not dialogShown(c), outcome .. ": leaving the tab closed the dialog")
        c.tabs[1].scripts.OnClick(c.tabs[1])
        c.advance(0.5)
        local button = rowBuy(c)
        check(button and visible(button), outcome .. ": the row offers Buy again")
        c.click(button)
        c.advance(1.5)
        equal(#c.ah.searches, 1, outcome .. ": no new search while the outcome is pending")
        check(not dialogShown(c), outcome .. ": no dialog")
        equal(#c.ah.bids, 1, outcome .. ": no second PlaceBid")
        if outcome == "completed" then
            c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 7)
        else
            c.advance(4)
        end
        c.advance(5)
        check(c.click(rowBuy(c)), outcome .. ": the row's Buy took the click")
        check(dialogShown(c), outcome .. ": Buy works again")
        c.advance(2)
        equal(#c.ah.searches, 2, outcome .. ": one new search")
        equal(#c.ah.bids, 1, outcome .. ": bids")
    end
end)

test("queue fix2 F4: a new search of an item key waits 1 s after the last result event for it as well", function()
    local c = boot()
    c.ah.keyKnown["501:0"] = true
    c.ah.searchListings["501:0"] = { auction(7, 500) }
    c.ah.answerDelay, c.ah.repeatDelay = 0.82, 0.38
    local start = c.now
    local r1 = queueSearch()
    c.advance(0.83)
    equal(r1.done, 1, "the first search answered at +0.82 s")
    TC.AuctionQueue.CancelAll()
    c.advance(0.07)
    local r2 = { done = 0, failed = 0 }
    TC.AuctionQueue.Search(KEY, {
        done = function() r2.done, r2.at = r2.done + 1, c.now end,
        failed = function() r2.failed = r2.failed + 1 end,
    })
    -- the repeat of the first answer comes at +1.2 s
    c.advance(0.31)
    equal(r2.done + r2.failed, 0, "the repeat at +1.2 s is not the second search's answer")
    c.advance(5)
    equal(#c.ah.searches, 2, "the second search was sent")
    local sentAt = c.ah.searches[2].at
    check(sentAt - start >= 2.2 - 1e-9, "sent 1 s or more after the last result event (+1.2 s), got +" .. (sentAt - start))
    equal(r2.done, 1, "answered")
    check(r2.at >= sentAt + c.ah.answerDelay - 1e-9, "by its own answer")
    c.advance(5)
    equal(r2.done + r2.failed, 1, "answered once")
end)

---------------------------------------------------------------- Visual pass: control styles (TC-36)

---------------------------------------------------------------- Buy follow-ups (TC-33): re-offer, review points, style

local SOLD_CHEAPEST = "That auction was sold. The cheapest is now:"
local SOLD_SAME = "That auction was sold. Another is for sale at the same price:"
local LOOKING = "That auction was sold. Looking for another"
-- A dialog whose first Buy the client refuses: the bid at 0.6 s, the error
-- 0.2 s later; the new results are what the next search answers.
local function refused(opts, results)
    local c = buyWhole(opts)
    c.ah.bidOutcome = "error"
    c.browses = #c.ah.sends
    openDialog(c)
    check(c.click(dialogOf(c).buyButton), "the first Buy took the click")
    c.ah.searchListings["501:0"] = results
    c.advance(0.25)
    return c
end
-- The new search waits 1 s after the key's last result event, then answers.
local function reoffered(c)
    c.advance(2)
end
local function noCallBefore(c, n, what)
    local before = c.ah.bids[n].before or { "(no trace)" }
    equal(#before, 0, what .. ": calls before PlaceBid in the click: " .. table.concat(before, ", "))
end

test("buy re-offer: a refused bid looks again with one search and offers the cheapest; only a new click buys it", function()
    local c = refused(nil, { auction(9, 700), auction(8, 650) })
    local d = dialogOf(c)
    check(dialogShown(c), "the dialog stays open")
    check(inDialog(c, LOOKING), "looking again")
    check(not (visible(d.buyButton) and d.buyButton:IsEnabled()), "no live Buy while looking")
    check(inDialog(c, "Cancel"), "Cancel while looking")
    reoffered(c)
    equal(#c.ah.searches, 2, "one new search")
    check(inDialog(c, SOLD_CHEAPEST), "the line above the price")
    check(inDialog(c, "6s 50c"), "the new cheapest price")
    check(not inDialog(c, "The price changed since the check."), "no price-changed line on a re-offer")
    check(visible(d.buyButton) and d.buyButton:IsEnabled(), "Buy live again")
    equal(#c.ah.sends, c.browses, "no check while the dialog offers")
    -- not bought without a click
    c.advance(30)
    equal(#c.ah.bids, 1, "no bid without a click")
    equal(#c.ah.searches, 2, "nothing searched without a click")
    c.ah.bidOutcome = "completed"
    check(c.click(d.buyButton), "the new click taken")
    equal(#c.ah.bids, 2, "bids")
    equal(c.ah.bids[2].auctionID, 8, "the offer's auction id")
    equal(c.ah.bids[2].amount, 650, "the offer's amount")
    equal(c.ah.bids[2].inClick, true, "inside the click")
    equal(c.ah.bids[2].button, d.buyButton, "the dialog's Buy")
    noCallBefore(c, 2, "re-offer")
    c.advance(0.25)
    check(not dialogShown(c), "completed: closed")
    c.advance(5)
    equal(#c.ah.sends, c.browses + 1, "one check")
    equal(#c.ah.searches, 2, "searches")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("buy re-offer: the same price reads Another is for sale at the same price:", function()
    local c = refused(nil, { auction(8, 500) })
    reoffered(c)
    check(inDialog(c, SOLD_SAME), "the same-price line")
    check(not inDialog(c, SOLD_CHEAPEST), "not the cheapest line")
    check(inDialog(c, "5s"), "the price")
    c.ah.bidOutcome = "completed"
    c.click(dialogOf(c).buyButton)
    equal(c.ah.bids[2].auctionID, 8, "the new auction")
end)

test("buy re-offer: a second refusal offers again; each buyout has its own 5-second limit; one check", function()
    local c = refused(nil, { auction(8, 650) })
    reoffered(c)
    local d = dialogOf(c)
    c.ah.searchListings["501:0"] = { auction(9, 800) }
    c.click(d.buyButton)
    equal(#c.ah.bids, 2, "the second bid")
    c.click(d.buyButton)
    d.buyButton.scripts.OnClick(d.buyButton)
    equal(#c.ah.bids, 2, "one click, one bid")
    c.advance(0.25)
    check(inDialog(c, LOOKING), "looking again after the second refusal")
    reoffered(c)
    equal(#c.ah.searches, 3, "one more search")
    check(inDialog(c, SOLD_CHEAPEST) and inDialog(c, "8s"), "offered again")
    -- the third buyout gets no answer: the first two limits end nothing
    c.ah.bidOutcome = "silent"
    c.click(d.buyButton)
    equal(c.ah.bids[3].auctionID, 9, "the third offer's id")
    equal(c.ah.bids[3].amount, 800, "the third offer's amount")
    c.advance(4.5)
    check(buyingShown(c), "still buying 4.5 s after the third bid, past the first bids' limits")
    equal(#c.ah.sends, c.browses, "no check yet")
    c.advance(0.6)
    check(inDialog(c, "The purchase did not go through."), "the third bid's limit")
    equal(visible(d.buyButton), false, "no Buy after silence")
    c.advance(5)
    equal(#c.ah.sends, c.browses + 1, "one check")
    equal(#c.ah.searches, 3, "no search after silence")
    c.click(d.closeButton)
    c.advance(5)
    equal(#c.ah.sends, c.browses + 1, "still one check")
end)

test("buy re-offer: nothing left reads This item is no longer for sale.; a failed search the failure; one check each", function()
    for _, way in ipairs({ "nothing", "own only", "failed" }) do
        local results = way == "nothing" and {}
            or { auction(5, 100, { containsOwnerItem = true }), auction(6, 120, { containsAccountItem = true }) }
        local c = refused(nil, results)
        if way == "failed" then c.ah.silent = true end
        c.advance(way == "failed" and 8 or 2)
        local text = way == "failed" and "The purchase did not go through." or "This item is no longer for sale."
        check(inDialog(c, text), way .. ": " .. text)
        check(inDialog(c, "Close"), way .. ": Close")
        equal(visible(dialogOf(c).buyButton), false, way .. ": no Buy")
        c.advance(5)
        equal(#c.ah.sends, c.browses + 1, way .. ": one check")
        c.click(dialogOf(c).closeButton)
        check(not dialogShown(c), way .. ": closed")
        c.advance(5)
        equal(#c.ah.sends, c.browses + 1, way .. ": still one check")
        equal(#c.ah.bids, 1, way .. ": bids")
    end
end)

test("buy re-offer: silence for 5 s gives the failure, no new search and no offer; a late error changes nothing", function()
    local c = buyWhole()
    c.ah.bidOutcome = "silent"
    local browses = #c.ah.sends
    openDialog(c)
    c.ah.searchListings["501:0"] = { auction(8, 650) }
    c.click(dialogOf(c).buyButton)
    c.advance(5.2)
    check(inDialog(c, "The purchase did not go through."), "failed")
    c.fire("AUCTION_HOUSE_SHOW_ERROR", 4)
    c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 8)
    c.advance(10)
    equal(#c.ah.searches, 1, "no new search")
    check(not inDialog(c, SOLD_CHEAPEST) and not inDialog(c, LOOKING), "no offer")
    equal(visible(dialogOf(c).buyButton), false, "no Buy")
    check(inDialog(c, "The purchase did not go through."), "still failed")
    equal(#c.ah.sends, browses + 1, "one check")
    equal(#c.ah.bids, 1, "bids")
end)

test("buy re-offer: an error event for nothing in flight does nothing", function()
    -- no dialog
    local c = buyWhole()
    local searches, sends = #c.ah.searches, #c.ah.sends
    c.fire("AUCTION_HOUSE_SHOW_ERROR", 1)
    c.advance(5)
    equal(#c.ah.searches, searches, "no dialog: searches")
    equal(#c.ah.sends, sends, "no dialog: browses")
    check(not dialogShown(c), "no dialog: none opened")
    -- finding, and offering before any click
    c.click(rowBuy(c))
    c.fire("AUCTION_HOUSE_SHOW_ERROR", 1)
    check(inDialog(c, "Finding the cheapest auction"), "finding: unchanged")
    c.advance(0.6)
    c.fire("AUCTION_HOUSE_SHOW_ERROR", 1)
    c.advance(5)
    check(inDialog(c, "5s") and not inDialog(c, SOLD_CHEAPEST) and not inDialog(c, SOLD_SAME), "offer: unchanged")
    equal(#c.ah.searches, 1, "offer: no new search")
    equal(#c.ah.sends, sends, "offer: no check")
    -- after a completed purchase
    c.click(dialogOf(c).buyButton)
    c.advance(6)
    local after = #c.ah.searches
    c.fire("AUCTION_HOUSE_SHOW_ERROR", 1)
    c.advance(5)
    equal(#c.ah.searches, after, "completed: no new search")
    check(not dialogShown(c), "completed: stays closed")
    equal(#c.ah.bids, 1, "bids")
    equal(#c.errors, 0, "errors")
end)

-- TC-33 review: AUCTION_HOUSE_SHOW_ERROR is one event for every auction
-- house error. A first Buy on auction 7 with no outcome, the next search
-- answering auction 8 at 6s 50c; then the error with code (Lua's nil when
-- omitted; fire = false fires none).
local FAILED = "The purchase did not go through."
local function bidSilent(code, opts, fire)
    local c = buyWhole(opts)
    c.ah.bidOutcome = "silent"
    c.browses = #c.ah.sends
    openDialog(c)
    c.ah.searchListings["501:0"] = { auction(8, 650) }
    check(c.click(dialogOf(c).buyButton), "the first Buy took the click")
    c.advance(0.2)
    if fire ~= false then c.fire("AUCTION_HOUSE_SHOW_ERROR", code) end
    return c
end
-- Every way to click the dialog's Buy; answers the number of bids after.
local function clickAll(c)
    local d = dialogOf(c)
    c.click(d.buyButton)
    d.buyButton.scripts.OnClick(d.buyButton, "LeftButton", false)
    c.key("ENTER")
    return #c.ah.bids
end

test("buy error codes: ItemNotFound and ItemNotAvailable look again and offer, with and without the enum", function()
    for _, absent in ipairs({ false, true }) do
        for _, code in ipairs({ 4, 25 }) do
            local what = ("code %d, enum %s"):format(code, absent and "absent" or "present")
            local c = bidSilent(code, absent and { client = { noAuctionErrors = true } } or nil)
            check(inDialog(c, LOOKING), what .. ": looking again")
            reoffered(c)
            equal(#c.ah.searches, 2, what .. ": one new search")
            check(inDialog(c, SOLD_CHEAPEST) and inDialog(c, "6s 50c"), what .. ": the re-offer")
            equal(#c.ah.sends, c.browses, what .. ": no check while offering")
            equal(#c.ah.bids, 1, what .. ": bids")
            equal(#c.errors, 0, what .. ": errors")
        end
    end
end)

test("buy error codes: every other code, none or a string ends as the failure: no new search, one check", function()
    local codes = { { 0 }, { 1 }, { 7 }, { 10 }, { 12 }, { 23 }, { 24 }, { nil, "nil" }, { "4", "the string 4" } }
    for _, entry in ipairs(codes) do
        local what = "code " .. (entry[2] or tostring(entry[1]))
        local c = bidSilent(entry[1])
        check(inDialog(c, FAILED), what .. ": " .. FAILED)
        check(inDialog(c, "Close"), what .. ": Close")
        check(not inDialog(c, LOOKING) and not inDialog(c, SOLD_CHEAPEST) and not inDialog(c, SOLD_SAME),
            what .. ": no sold line")
        equal(visible(dialogOf(c).buyButton), false, what .. ": no Buy")
        c.advance(10)
        equal(#c.ah.searches, 1, what .. ": no new search")
        equal(#c.ah.sends, c.browses + 1, what .. ": one check")
        equal(clickAll(c), 1, what .. ": bids")
        c.click(dialogOf(c).closeButton)
        check(not dialogShown(c), what .. ": closed")
        c.advance(5)
        equal(#c.ah.sends, c.browses + 1, what .. ": still one check")
        equal(#c.errors, 0, what .. ": errors")
    end
end)

test("buy completion wins: the first auction completing while a re-offer is shown withdraws it", function()
    local c = bidSilent(4)
    reoffered(c)
    check(inDialog(c, SOLD_CHEAPEST), "the re-offer is shown")
    c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 7)
    check(not dialogShown(c), "completed: closed")
    equal(clickAll(c), 1, "no bid after the completion")
    c.advance(10)
    equal(#c.ah.bids, 1, "bids: the one click")
    equal(#c.ah.searches, 2, "searches")
    equal(#c.ah.sends, c.browses + 1, "one check")
    equal(#c.errors, 0, "errors")
end)

test("buy completion wins: the first auction completing while the re-offer's bid is in flight ends as completed", function()
    local c = bidSilent(4)
    reoffered(c)
    check(c.click(dialogOf(c).buyButton), "the re-offer's click")
    equal(#c.ah.bids, 2, "the second bid")
    c.advance(0.1)
    c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 7)
    check(not dialogShown(c), "completed: closed")
    -- the second bid's own outcome, either one, changes nothing
    c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 8)
    c.fire("AUCTION_HOUSE_SHOW_ERROR", 4)
    equal(clickAll(c), 2, "no bid after the completion")
    c.advance(10)
    check(not dialogShown(c), "stays closed")
    equal(#c.ah.bids, 2, "bids: the two clicks")
    equal(#c.ah.searches, 2, "searches")
    equal(#c.ah.sends, c.browses + 1, "one check")
    equal(#c.errors, 0, "errors")
    -- a new dialog opens and offers again
    openDialog(c)
    check(dialogShown(c), "a new dialog")
end)

test("buy completion wins: the first auction completing while looking again ends as completed; nothing is offered", function()
    local c = bidSilent(4)
    check(inDialog(c, LOOKING), "looking again")
    c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 7)
    check(not dialogShown(c), "completed: closed")
    equal(clickAll(c), 1, "no bid after the completion")
    c.advance(10)
    check(not dialogShown(c), "stays closed")
    check(not inDialog(c, SOLD_CHEAPEST), "no offer")
    equal(#c.ah.bids, 1, "bids: the one click")
    equal(#c.ah.sends, c.browses + 1, "one check")
    equal(#c.errors, 0, "errors")
end)

test("buy completion wins: a completion after the limit or a refusal closes the dialog as completed; one check", function()
    for _, way in ipairs({ "limit", "refusal" }) do
        local c = bidSilent(7, nil, way == "refusal")
        if way == "limit" then c.advance(5.1) end
        check(inDialog(c, FAILED), way .. ": the failure")
        c.advance(5)
        equal(#c.ah.sends, c.browses + 1, way .. ": one check")
        c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 9)
        check(inDialog(c, FAILED), way .. ": another auction's completion changes nothing")
        c.fire("AUCTION_HOUSE_PURCHASE_COMPLETED", 7)
        check(not dialogShown(c), way .. ": completed: closed")
        equal(clickAll(c), 1, way .. ": no bid after the completion")
        c.advance(10)
        equal(#c.ah.bids, 1, way .. ": bids")
        equal(#c.ah.searches, 1, way .. ": searches")
        equal(#c.ah.sends, c.browses + 1, way .. ": still one check")
        equal(#c.errors, 0, way .. ": errors")
    end
end)

test("buy re-offer safety 5: Cancel, Escape, leaving the tab, closing the window while looking or on a re-offer buy nothing", function()
    local ways = {
        cancel = function(c) c.click(dialogOf(c).closeButton) end,
        escape = function(c) equal(c.key("ESCAPE").passed, false, "Escape taken by the dialog") end,
        leave = function(c) selectBuy(); c.tabs[1].frameRef:Hide() end,
        close = function(c) c.closeAuction() end,
    }
    for name, way in pairs(ways) do
        for _, phase in ipairs({ "looking", "offer" }) do
            local what = name .. ", " .. phase
            local c = refused(nil, { auction(8, 650) })
            if phase == "offer" then reoffered(c) end
            local searches = #c.ah.searches
            way(c)
            check(not dialogShown(c), what .. ": closed")
            c.advance(30)
            equal(#c.ah.bids, 1, what .. ": no bid")
            -- the new search waits 1 s, so looking stops it before its send
            equal(#c.ah.searches, phase == "looking" and 1 or searches, what .. ": the search stopped")
            -- the player's own close runs the check once; leaving reads nothing
            local checks = (name == "cancel" or name == "escape") and 1 or 0
            equal(#c.ah.sends, c.browses + checks, what .. ": checks")
            if checks == 1 then
                check(c.click(rowBuy(c)), what .. ": a later Buy on the row works")
                c.advance(2)
                check(inDialog(c, "6s 50c") and not inDialog(c, SOLD_CHEAPEST), what .. ": a fresh first offer")
            end
            equal(#c.errors, 0, what .. ": errors")
        end
    end
end)

test("buy re-offer safety 1 to 4: one bid per click, inside it, the shown offer's id and amount, never the own or the account's", function()
    local c = refused(nil, { auction(5, 100, { containsOwnerItem = true }), auction(6, 120, { containsAccountItem = true }),
        auction(9, 900), auction(8, 650) })
    reoffered(c)
    local d = dialogOf(c)
    check(inDialog(c, "6s 50c"), "4: the own and the account's cheaper auctions skipped")
    c.ah.bidOutcome = "silent"
    c.click(d.buyButton)
    c.click(d.buyButton)
    d.buyButton.scripts.OnClick(d.buyButton, "LeftButton", true)
    for _ = 1, 3 do c.key("ENTER") end
    equal(#c.ah.bids, 2, "2: one click, one bid")
    equal(c.ah.bids[2].inClick and c.ah.bids[2].button == d.buyButton, true, "1: inside the dialog Buy's click")
    noCallBefore(c, 2, "1")
    equal(c.ah.bids[2].auctionID .. ":" .. c.ah.bids[2].amount, "8:650", "3: the offer's id and amount")
    equal(d.price.amount, 650, "3: the price shown is that number")
end)

test("buy re-offer safety 6: the re-offer's Buy follows money, the client's ready state and the queue", function()
    local c = refused(nil, { auction(8, 650) })
    reoffered(c)
    local d = dialogOf(c)
    equal(d.buyButton:IsEnabled(), true, "on")
    c.money = 649
    c.fire("PLAYER_MONEY")
    equal(d.buyButton:IsEnabled(), false, "money short")
    check(find(c, function(w) return w.text == "You do not have enough money." and visible(w) and under(w, d) end), "the money line")
    c.money = 650
    c.fire("PLAYER_MONEY")
    equal(d.buyButton:IsEnabled(), true, "money back")
    c.ah.ready = false
    c.advance(0.21)
    equal(d.buyButton:IsEnabled(), false, "not ready")
    c.ah.ready = true
    c.fire("AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
    equal(d.buyButton:IsEnabled(), true, "ready")
    -- another read overlapping the offer: off while the queue is busy, on
    -- again when it is idle, never left off
    TC.AuctionQueue.Browse({ searchString = "x", sorts = {}, filters = {} }, 1, { done = function() end, failed = function() end })
    c.advance(0.21)
    equal(d.buyButton:IsEnabled(), false, "queue busy")
    c.advance(2)
    equal(d.buyButton:IsEnabled(), true, "queue idle: on again")
    equal(#c.ah.bids, 1, "bids")
    equal(#c.ah.sends, c.browses + 1, "only that browse, no check while offering")
end)

test("buy re-offer safety 7: after a refusal only one search runs; nothing more is read or bought without a click", function()
    local c = refused(nil, { auction(8, 650) })
    reoffered(c)
    c.advance(60)
    equal(#c.ah.searches, 2, "searches")
    equal(#c.ah.bids, 1, "bids")
    equal(#c.ah.sends, c.browses, "browses")
end)

test("R4: a raise while computing whether Buy is allowed leaves it not allowed", function()
    local c = buyWhole()
    openDialog(c)
    local d = dialogOf(c)
    equal(d.buyButton:IsEnabled(), true, "on")
    local errors = #c.errors
    c.ah.readyRaises = true
    c.fire("PLAYER_MONEY")
    equal(#c.errors, errors + 1, "the raise reported")
    -- the button was not redrawn: the click handler must refuse on its own
    check(c.click(d.buyButton), "the stale button takes the click")
    d.buyButton.scripts.OnClick(d.buyButton)
    equal(#c.ah.bids, 0, "no bid")
    c.ah.readyRaises = nil
    c.fire("PLAYER_MONEY")
    check(c.click(d.buyButton), "on again")
    equal(#c.ah.bids, 1, "one bid once it computes")
end)

test("R2: a draw that raises when the 5-second limit fails the buyout still ends the flow and runs the check", function()
    local c = buyWhole()
    c.ah.bidOutcome = "silent"
    local browses = #c.ah.sends
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(4.9)
    local errors = #c.errors
    c.qualityColorRaises = 1
    local ok, err = pcall(c.advance, 0.3)
    check(ok, "the limit's timer did not raise: " .. tostring(err))
    equal(#c.errors, errors + 1, "the raise reported")
    c.advance(5)
    equal(#c.ah.sends, browses + 1, "the check ran")
    c.click(dialogOf(c).closeButton)
    check(c.click(rowBuy(c)), "a later Start works")
    equal(#c.ah.bids, 1, "bids")
end)

test("R3: the click's recorder sees global functions, pcall, xpcall and TC module calls before PlaceBid, then restores them", function()
    local c = buyWhole()
    local getTime, queueIdle = GetTime, TC.AuctionQueue.IsIdle
    local button = CreateFrame("Button", nil, UIParent)
    button:SetScript("OnClick", function()
        GetTime()
        PlaySound(856)
        InCombatLockdown()
        pcall(function() end)
        xpcall(function() end, print)
        TC.AuctionQueue.IsIdle()
        C_AuctionHouse.PlaceBid(1, 1)
        GetTime()
    end)
    c.click(button)
    local before = table.concat(c.ah.bids[1].before, ",")
    for _, name in ipairs({ "GetTime", "PlaySound", "InCombatLockdown", "pcall", "xpcall", "TC.AuctionQueue.IsIdle" }) do
        check(("," .. before .. ","):find("," .. name .. ",", 1, true), name .. " recorded, got " .. before)
    end
    equal(#c.ah.bids[1].before, 6, "nothing after PlaceBid recorded: " .. before)
    equal(GetTime, getTime, "GetTime restored")
    equal(TC.AuctionQueue.IsIdle, queueIdle, "TC.AuctionQueue.IsIdle restored")
    -- and the dialog's click makes none of them
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    noCallBefore(c, 2, "the dialog")
end)

-- The Blizzard parts the dialog is built from, and a client without them.
local STYLE_TEMPLATES = { DialogBorderDarkTemplate = true, MoneyDisplayFrameTemplate = true, SpinnerTemplate = true,
    UIPanelButtonTemplate = true }
test("buy style: with the templates the dialog is Blizzard's buy dialog in layout and art", function()
    local c = buyWhole({ listed = 450, results = { auction(7, 500) } })
    c.qualityColors = { [2] = { 0.12, 1, 0 } }
    c.money = 499
    openDialog(c)
    local d = dialogOf(c)
    equal(d.border and d.border.template, "DialogBorderDarkTemplate", "the dark dialog border")
    equal(d.price.template, "MoneyDisplayFrameTemplate", "the money display")
    equal(d.price.amount, 500, "the money display's amount")
    equal(d.price.font, PriceFontRed, "the price in red when short")
    equal(d.price.calls.SetResizeToFit and d.price.calls.SetResizeToFit[1], true, "sized to fit")
    equal(d.spinner and d.spinner.template, "SpinnerTemplate", "the large spinner")
    equal(d.spinner.width, 60, "60 wide")
    equal(d.box.width, 420, "420 wide")
    for _, b in ipairs({ d.buyButton, d.closeButton }) do
        equal(b.template, "UIPanelButtonTemplate", "panel buttons")
        equal(b.width .. "x" .. b.height, "120x22", "120 x 22")
    end
    equal(d.buyButton.points[1].x .. "," .. d.buyButton.points[1].y, "-64,18", "Buy at -64, 18")
    equal(d.closeButton.points[1].x .. "," .. d.closeButton.points[1].y, "64,18", "Cancel at 64, 18")
    local color = d.nameText.textColor
    equal(color[1] .. "," .. color[2] .. "," .. color[3], "0.12,1,0", "the name in its quality colour")
    check(visible(d.changedText) and d.changedText.text == "The price changed since the check.", "the changed line")
    check(visible(d.hintText), "the bind hint")
    check(visible(d.moneyText), "the money line")
    c.money = 100 * 10000
    c.fire("PLAYER_MONEY")
    equal(d.price.font, PriceFontWhite, "white when affordable")
    c.ah.bidOutcome = "silent"
    c.click(d.buyButton)
    noCallBefore(c, 1, "with templates")
    check(visible(d.overlay) and visible(d.spinner), "overlay and spinner while buying")
    check(not inDialog(c, "Buying"), "the spinner, not the word")
    c.advance(5.2)
    check(not visible(d.overlay), "no overlay after")
    equal(d.closeButton.points[1].x .. "," .. d.closeButton.points[1].y, "0,18", "one centred Close")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("buy style: without the templates and atlases the plain dialog has every text and both buttons", function()
    for _, atlases in ipairs({ false, true }) do
        local what = atlases and "atlases, no templates" or "neither"
        local c = buyWhole({ listed = 450, results = { auction(7, 500) },
            client = { noTemplates = STYLE_TEMPLATES, noAtlases = not atlases } })
        local errors = #c.errors
        c.click(rowBuy(c))
        local d = dialogOf(c)
        equal(d.border, nil, what .. ": no border")
        equal(d.spinner, nil, what .. ": no spinner")
        check(inDialog(c, "Finding the cheapest auction"), what .. ": Finding")
        check(visible(d.buyButton) and inDialog(c, "Cancel"), what .. ": both buttons")
        c.advance(0.6)
        check(inDialog(c, "5s"), what .. ": the price as text")
        check(inDialog(c, "The price changed since the check."), what .. ": changed")
        check(visible(d.hintText) and d.hintText.text:find("binds when equipped", 1, true), what .. ": the hint")
        c.money = 499
        c.fire("PLAYER_MONEY")
        check(inDialog(c, "You do not have enough money."), what .. ": the money line")
        c.money = 100 * 10000
        c.fire("PLAYER_MONEY")
        c.ah.bidOutcome = "error"
        c.ah.searchListings["501:0"] = { auction(8, 650) }
        c.click(d.buyButton)
        noCallBefore(c, 1, what)
        check(buyingShown(c) and inDialog(c, "Buying"), what .. ": the word Buying on the overlay")
        c.advance(0.25)
        check(inDialog(c, LOOKING), what .. ": looking again")
        reoffered(c)
        check(inDialog(c, SOLD_CHEAPEST) and inDialog(c, "6s 50c"), what .. ": the re-offer")
        c.ah.searchListings["501:0"] = {}
        c.click(d.buyButton)
        noCallBefore(c, 2, what .. ", re-offer")
        c.advance(0.25)
        reoffered(c)
        check(inDialog(c, "This item is no longer for sale.") and inDialog(c, "Close"), what .. ": gone and Close")
        equal(#c.errors, errors, what .. ": errors")
    end
    -- the spinner needs its atlases even where the template exists
    local c = buyWhole({ client = { noAtlases = true } })
    openDialog(c)
    equal(dialogOf(c).spinner, nil, "no atlases: no spinner")
    check(c.atlasAsked ~= nil, "the atlases were asked")
end)

local function noErrors(c, what)
    equal(#c.misuse, 0, what .. ": misuse of the fake: " .. table.concat(c.misuse, "; "))
    equal(#c.errors, 0, what .. ": errors: " .. table.concat(c.errors, "; "))
end
local function sentNothing(c, what)
    equal(#c.ah.sends, 0, what .. ": browses")
    equal(#c.ah.searches, 0, what .. ": searches")
    equal(#c.auctionTouches, 0, what .. ": C_AuctionHouse accesses (" .. table.concat(c.auctionTouches, ", ") .. ")")
end
-- The view's entries as the menu's texts: the first, a line, the rest.
local function expectedTexts(answer)
    local out = {}
    for i, e in ipairs(answer.entries) do
        out[#out + 1] = e.name
        if i == 1 then out[#out + 1] = "-" end
    end
    return table.concat(out, "|")
end
local function selectedTexts(c)
    local out = {}
    for _, e in ipairs(c.menuEntries()) do if e ~= "-" and e.selected then out[#out + 1] = e.text end end
    return table.concat(out, "|")
end

test("styles: nothing of the browser, no dropdown and no menu, is made before the tab is selected", function()
    local c = visitTwice({ appearances = manySlots() })
    equal(#findAll(c, function(w) return w.kind == "DropdownButton" end), 0, "dropdowns before the tab")
    equal(c.menuOpens, 0, "menus opened")
    -- ledger (slice B): the toggles are gone; no button of the browser yet
    equal(find(c, function(w) return w.kind == "Button" and (w.slot or w.mode) end), nil, "no slot button or toggle")
    local tabs = tabsOf(c)
    tabs[1].scripts.OnClick(tabs[1])
    equal(#findAll(c, function(w) return w.kind == "DropdownButton" end), 2,
        "dropdowns once the tab is selected: weapon type and funnel")
end)

test("styles: with Blizzard's menu templates the weapon type and the funnel are its dropdowns in the page's boxes", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local weapon, funnel = selector(c, 157), funnelOf(c)
    equal(weapon.template, "WowStyle1DropdownTemplate", "weapon type template")
    equal(funnel.template, "WowStyle1FilterDropdownTemplate", "funnel template")
    for _, d in ipairs({ weapon, funnel }) do
        equal(d.kind, "DropdownButton", d.template .. " kind")
        equal(d.resizeToText, false, d.template .. " does not resize to its text")
    end
    equal(weapon.width, 157, "weapon type width")
    equal(weapon.height, 25, "weapon type height is the template's own, not forced")
    equal(weapon.points[1].point .. " " .. weapon.points[1].x .. "," .. weapon.points[1].y, "LEFT 598,-50",
        "weapon type at x 598, centred on y 50")
    equal(funnel.width .. "x" .. funnel.height, "30x30", "funnel size")
    equal(funnel.points[1].x .. "," .. funnel.points[1].y, "743,-4", "funnel at x 743, y 4 (slice C)")
    equal(funnel.Text.text, "", "the funnel has no text with its art")
    check(visible(funnel) and not visible(weapon), "funnel shown, weapon type not on head")
    equal(#findAll(c, function(w) return w.kind == "Button" and (w.width == 150 or w.width == 157 or w.width == 138) end),
        0, "no fallback selector buttons, no class dropdown, no Filter button")
    noErrors(c, "templates")
end)

-- The class entries as the funnel's submenu shows them, in the fake's colours.
local CLASS_MENU = "All classes|-||cffWARRIORWarrior|r||cffPALADINPaladin|r||cffHUNTERHunter|r||cffROGUERogue|r|"
    .. "|cffPRIESTPriest|r||cffSHAMANShaman|r||cffMAGEMage|r||cffWARLOCKWarlock (this character)|r||cffDRUIDDruid|r"

test("styles: the funnel's class submenu lists All classes, a line, the classes in order, the chosen marked; a choice sends nothing", function()
    local c, tabs = visitTwice(classFixture(0))
    tabs[1].scripts.OnClick(tabs[1])
    local function submenu()
        openMenu(c, funnelOf(c))
        -- the class submenu (slice B: after the Source submenu)
        for _, e in ipairs(c.menuEntries()) do if e ~= "-" and e.submenu and e.text:find("^Class: ") then return e end end
    end
    local function texts(e)
        local out, marked = {}, {}
        for _, s in ipairs(e.submenu) do
            out[#out + 1] = s == "-" and "-" or s.text
            if s ~= "-" and s.selected then marked[#marked + 1] = s.text end
        end
        return table.concat(out, "|"), table.concat(marked, "|")
    end
    local e = submenu()
    equal(e.text, "Class: |cffWARLOCKWarlock|r", "the submenu names the class in its colour")
    local all, marked = texts(e)
    equal(all, CLASS_MENU, "entries")
    equal(marked, "|cffWARLOCKWarlock (this character)|r", "the chosen entry marked")
    check(c.choose("|cffDRUIDDruid|r"), "a Druid entry")
    equal(c.menu, nil, "the menu closed after the choice")
    equal(TC.BrowserState.View().classes.text, "Druid", "the state's class")
    check(textShown(c, "5 appearances"), "count under Druid")
    e = submenu()
    equal(e.text, "Class: |cffDRUIDDruid|r", "Druid named on the next opening")
    all, marked = texts(e)
    equal(marked, "|cffDRUIDDruid|r", "Druid marked")
    c.choose("All classes")
    equal(submenu().text, "Class: All classes", "All classes without a colour")
    funnelOf(c):CloseMenu()
    c.advance(5)
    sentNothing(c, "class")
    equal(#c.loadRequests, 0, "item data requests")
    noErrors(c, "class")
end)

test("styles: the weapon type dropdown shows the state's text, not the chosen radio's (OverrideText, not SetText)", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local weapon = selector(c, 157)
    slotButtons(c)[12].scripts.OnClick(slotButtons(c)[12])
    c.advance(1)
    check(weapon.disableSelectionText, "the text is set with OverrideText")
    equal(weapon.Text.text, "All weapon types", "the state's text")
    weapon:Hide()
    weapon:Show()
    openMenu(c, weapon)
    weapon:CloseMenu()
    equal(weapon.Text.text, "All weapon types", "still the state's text")
    noErrors(c, "weapon text")
end)

test("styles: the weapon type menu lists the slot's types, the chosen marked; a choice narrows and sends nothing", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local weapon = selector(c, 157)
    slotButtons(c)[12].scripts.OnClick(slotButtons(c)[12])
    c.advance(1)
    check(visible(weapon), "shown on main hand")
    equal(weapon.Text.text, "All weapon types", "its text")
    local texts = openMenu(c, weapon)
    equal(table.concat(texts, "|"), expectedTexts(TC.BrowserState.View().weaponTypes), "entries")
    equal(texts[1] .. texts[2], "All weapon types-", "All weapon types, then a line")
    equal(selectedTexts(c), "All weapon types", "All weapon types marked")
    check(c.choose("Daggers"), "a Daggers entry")
    equal(weapon.Text.text, "Daggers", "the chosen type")
    check(textShown(c, "10 appearances"), "count after choosing daggers")
    openMenu(c, weapon)
    equal(selectedTexts(c), "Daggers", "Daggers marked")
    -- an armor slot hides the dropdown and closes its menu
    slotButtons(c)[1].scripts.OnClick(slotButtons(c)[1])
    check(not visible(weapon), "hidden on head")
    equal(c.menu, nil, "its menu closed")
    c.advance(5)
    sentNothing(c, "weapon type")
    noErrors(c, "weapon type")
end)

-- ledger (slice B): the funnel's entries are slice B's; Reset filters shows
-- at the start too, the old saved Show (Not collected) not being the
-- default; with the sweep's choices Show is not greyed and combines (it
-- was fixed), and the class still works
test("styles: the funnel lists Show, For sale only, Source, Class, the sort, Scan when shown, the chosen marked; Show combines with For sale only", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    local texts = openMenu(c, funnel)
    equal(table.concat(texts, "|"), "All|Collected|Not collected|-|For sale only|Source|Class: |cffWARLOCKWarlock|r|-|Sort"
        .. "|Collections order|Price: low to high|Price: high to low|-|Scan prices when the tab opens|-|Reset filters", "entries at the start")
    equal(selectedTexts(c), "Not collected|Collections order", "Not collected and Collections order marked")
    check(c.choose("Collected"), "a Collected entry")
    check(textShown(c, "5 appearances"), "count after Collected")
    texts = openMenu(c, funnel)
    equal(selectedTexts(c), "Collected|Collections order", "Collected marked")
    equal(texts[#texts], "Reset filters", "Reset filters while a choice differs")
    funnel:CloseMenu()
    sweep()
    c.advance(10)
    openMenu(c, funnel)
    local entries = c.menuEntries()
    for i = 1, 3 do equal(entries[i].enabled, true, entries[i].text .. " not greyed with For sale only") end
    equal(selectedTexts(c), "Not collected|For sale only|Price: low to high", "the sweep's choices marked")
    check(c.choose("All"), "Show takes a pick")
    equal(TC.BrowserState.View().forSaleOnly, true, "For sale only stays with Show All")
    openMenu(c, funnel)
    check(c.choose("|cffMAGEMage|r"), "the class still works")
    equal(TC.BrowserState.View().classes.text, "Mage", "Mage chosen in For sale")
    equal(#c.ah.sends, 1, "browses: only the sweep's scan")
    noErrors(c, "funnel")
end)

test("styles: leaving the tab closes an open menu", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    openMenu(c, funnelOf(c))
    check(c.menu ~= nil, "the funnel's menu open")
    selectBuy()
    tabs[1].frameRef:Hide()
    equal(c.menu, nil, "closed with the panel")
end)

-- The same choices through each path; answers what the state shows after
-- each, and the auction house traffic.
local function choicesThrough(opts)
    local all = { appearances = manySlots() }
    for k, v in pairs(opts) do all[k] = v end
    local c, tabs = visitTwice(all)
    tabs[1].scripts.OnClick(tabs[1])
    local out = {}
    local function note()
        local v = TC.BrowserState.View()
        out[#out + 1] = table.concat({ v.count, v.classes.text, v.filter, v.weaponTypes and v.weaponTypes.text or "-",
            tostring(v.page), tostring(v.filtersChanged) }, "/")
    end
    local _, choose = openMenu(c, funnelOf(c))
    choose("All")
    note()
    _, choose = openMenu(c, funnelOf(c))
    choose("|cffMAGEMage|r")
    note()
    slotButtons(c)[12].scripts.OnClick(slotButtons(c)[12])
    _, choose = openMenu(c, selector(c, 157))
    choose("Daggers")
    note()
    _, choose = openMenu(c, selector(c, 157))
    choose("All weapon types")
    note()
    _, choose = openMenu(c, funnelOf(c))
    choose("Reset filters")
    note()
    c.advance(5)
    return table.concat(out, " ; "), c
end

test("styles: without the menu templates, or without the menu API, the funnel and the weapon type are buttons with their own lists and act as before", function()
    local expected, tc = choicesThrough({})
    sentNothing(tc, "templates")
    for _, opts in ipairs({ { noMenuTemplates = true }, { noMenuAPI = true } }) do
        local what = next(opts)
        local got, c = choicesThrough(opts)
        equal(got, expected, what .. ": the same effects as the template path")
        local funnel, weapon = funnelOf(c), selector(c, 157)
        for _, b in ipairs({ funnel, weapon }) do
            equal(b.kind, "Button", what .. ": kind")
            equal(b.template, "UIPanelButtonTemplate", what .. ": template")
            check(b.menu, what .. ": its own menu")
        end
        equal(funnel.points[1].x .. "," .. funnel.points[1].y, "743,-4", what .. ": funnel position")
        equal(weapon.height, 22, what .. ": the fallback weapon type button keeps its own height")
        -- ledger (slice B): the list holds slice B's entries, each checkbox
        -- marked by its text; Show is not greyed with For sale only (it was)
        -- ledger (slice E, E4): the fixture's appearances are all World Drop,
        -- so Source lists that one entry (it listed all seven)
        local texts = openMenu(c, funnel)
        equal(table.concat({ texts[1], texts[4], texts[5], texts[6], texts[16], texts[19], #texts }, "|"),
            "All|[ ] For sale only|[x] Source: World Drop|All classes|Sort: Collections order|[ ] Scan prices when the tab opens|19",
            what .. ": Show, For sale only, Source, the classes, the sort, Scan when shown")
        funnel.close()
        sentNothing(c, what)
        sweep()
        openMenu(c, funnel)
        local show = findAll(c, function(w) return w.kind == "Button" and w.parent == funnel.menu and visible(w) end)
        equal(show[1].enabled, true, what .. ": Show not greyed with For sale only")
        equal(show[4].text, "[x] For sale only", what .. ": For sale only ticked")
        noErrors(c, what)
    end
end)

-- Every action button of the panel, with an item list open: the status
-- line's 90 x 20 (Scan again) or 110 x 20 (Price this slot), the empty
-- state's 160 x 22, Check again 90 x 20, a row's Buy 40 x 18.
local function actionButtons(c)
    return findAll(c, function(w) return w.kind == "Button" and w.scripts.OnClick and w.width and
        ((w.width == 90 and w.height == 20) or (w.width == 110 and w.height == 20) or (w.width == 160 and w.height == 22)
            or (w.width == 40 and w.height == 18)) end)
end

test("styles: the action buttons are the auction house's UIPanelButtonTemplate, or bare buttons without it", function()
    for _, opts in ipairs({ {}, { noButtonTemplate = true } }) do
        local what = opts.noButtonTemplate and "without the template" or "with the template"
        local c, tabs = visitTwice({ appearances = Fake.appearances(30, 0), noButtonTemplate = opts.noButtonTemplate })
        tabs[1].scripts.OnClick(tabs[1])
        local frames = tileFrames(c)
        frames[1].button.scripts.OnClick(frames[1].button)
        c.advance(10)
        frames[1].button.scripts.OnClick(frames[1].button)
        local buttons = actionButtons(c)
        local sizes = {}
        for _, b in ipairs(buttons) do
            local key = b.width .. "x" .. b.height
            sizes[key] = (sizes[key] or 0) + 1
            equal(b.template, not opts.noButtonTemplate and "UIPanelButtonTemplate" or nil, what .. ": " .. key .. " template")
        end
        equal(sizes["110x20"], 1, what .. ": Price this slot")
        equal(sizes["90x20"], 1, what .. ": Check again")
        equal(sizes["160x22"], 1, what .. ": the empty state's button")
        equal(sizes["40x18"], 4, what .. ": a Buy per row")
        -- the empty state's button still forwards its action
        TC.BrowserState.CloseList()
        TC.BrowserState.SetFilter("collected")
        local button = find(c, function(w) return w.kind == "Button" and w.text == "Show all" and visible(w) end)
        check(button and c.click(button), what .. ": Show all clicked")
        equal(TC.BrowserState.View().filter, "All", what .. ": Show All after Show all")
        noErrors(c, what)
    end
end)

---------------------------------------------------------------- Layout B, steps 1 to 5 (TC-37): state

local function openID()
    local l = TC.BrowserState.View().list
    return l and l.appearance.id
end

test("B state: 24 tiles a page with a tile open and closed; opening and closing never change the page", function()
    local c = checkState()
    TC.BrowserState.NextPage()
    local v = TC.BrowserState.View()
    local last = v.tiles[24]
    openChecked(c, last)
    v = TC.BrowserState.View()
    equal(#v.tiles, 24, "tiles a page with a tile open")
    equal(v.page, 2, "page after opening the 48th tile")
    equal(v.pageText, "Page 2 / 16", "page text with a tile open")
    check(v.tiles[24].open, "the open tile keeps its place")
    TC.BrowserState.CloseList()
    v = TC.BrowserState.View()
    equal(#v.tiles, 24, "tiles a page after closing")
    equal(v.page, 2, "page after closing")
    equal(c.ah.sends[1] ~= nil, true, "the click on an unchecked tile checked it")
end)

test("B state: a second click on the open tile closes it, another tile moves it, the close mark closes it", function()
    local c, tiles = checkState()
    click(tiles[1])
    click(tiles[2])
    c.advance(10)
    local sends = #c.ah.sends
    click(tiles[1])
    equal(openID(), tiles[1].appearance.id, "a click on a kept result opens it")
    click(tiles[1])
    equal(openID(), nil, "a second click on the open tile closes the flyout")
    click(tiles[1])
    equal(openID(), tiles[1].appearance.id, "a third click opens it again")
    equal(#c.ah.sends, sends, "no read for a kept result")
    click(tiles[2])
    equal(openID(), tiles[2].appearance.id, "another tile moves it")
    TC.BrowserState.CloseList()
    equal(openID(), nil, "CloseList closes it")
end)

test("B state: a page turn by arrow or wheel, a slot change and a toggle change close the flyout", function()
    local c, tiles = checkState()
    local function reopen()
        click(TC.BrowserState.View().tiles[1])
        if not openID() then
            c.advance(10)
            click(TC.BrowserState.View().tiles[1])
        end
        check(openID(), "open")
    end
    reopen()
    TC.BrowserState.NextPage()
    equal(openID(), nil, "closed by the next arrow")
    reopen()
    TC.BrowserState.PreviousPage()
    equal(openID(), nil, "closed by the previous arrow")
    reopen()
    TC.BrowserState.Wheel(-1)
    equal(TC.BrowserState.View().page, 2, "the wheel down turns to the next page")
    equal(openID(), nil, "closed by the wheel")
    reopen()
    TC.BrowserState.Wheel(1)
    equal(TC.BrowserState.View().page, 1, "the wheel up turns back")
    equal(openID(), nil, "closed by the wheel up")
    reopen()
    -- ledger (slice B): the toggles are filters now, which close the flyout
    -- when its tile leaves the page (next test); here the tile, not for
    -- sale, leaves it both times
    sweep()
    equal(openID(), nil, "closed by the sweep toggle")
    c.advance(10)
    catalogue()
    reopen()
    sweep()
    catalogue()
    equal(openID(), nil, "closed by the catalogue toggle")
    reopen()
    TC.BrowserState.SelectSlot("legs")
    equal(openID(), nil, "closed by a slot change")
end)

test("B state: a Show or class change closes the flyout only when its tile leaves the page", function()
    local c = classState(50)
    openChecked(c, TC.BrowserState.View().tiles[1])
    local id = openID()
    check(id, "open")
    TC.BrowserState.SetFilter("notCollected")
    equal(openID(), id, "a Show change that keeps the tile on page 1 keeps it")
    TC.BrowserState.SetFilter("collected")
    equal(openID(), nil, "a Show change that removes the tile closes it")
    TC.BrowserState.SetFilter("all")
    TC.BrowserState.NextPage()
    openChecked(c, TC.BrowserState.View().tiles[1])
    check(openID(), "open on page 2")
    c.advance(10)
    local sends = #c.ah.sends
    TC.BrowserState.SelectClass(1)
    equal(TC.BrowserState.View().page, 1, "the class change goes to page 1")
    equal(openID(), nil, "the tile is not on page 1: closed")
    c.advance(10)
    equal(#c.ah.sends, sends, "the class change reads nothing")
end)

test("B state: arrows and the wheel turn pages and read nothing; the view carries no wheel glow", function()
    local c = checkState()
    local v = TC.BrowserState.View()
    equal(v.wheelGlow, nil, "no wheel glow in the view")
    TC.BrowserState.NextPage()
    TC.BrowserState.NextPage()
    equal(TC.BrowserState.View().page, 3, "two arrow clicks: page 3")
    TC.BrowserState.Wheel(-1)
    equal(TC.BrowserState.View().page, 4, "the wheel turns on")
    TC.BrowserState.Wheel(1)
    TC.BrowserState.PreviousPage()
    equal(TC.BrowserState.View().page, 2, "back by the wheel and the arrow")
    equal(#c.ah.sends, 0, "paging reads nothing")
end)

-- ledger (slice B): run on the default Show (slice G: Not collected, was
-- All) with nothing else saved but Scan when shown off: the start is no
-- mark; All is a change; Reset goes back to Not collected. The sweep's choices are filters now, so
-- they show the mark (the sweep view's fixed Show was none), and Reset
-- clears them; filterFixed is gone.
test("B state: the funnel's Show and class choices, the changed mark and Reset filters; nothing is read", function()
    local c = checkState(nil, { saved = { scanWhenShown = false } })
    local v = TC.BrowserState.View()
    equal(v.filtersChanged, false, "at the start nothing differs")
    local names = {}
    for i, e in ipairs(v.filters) do names[i] = e.name .. (e.selected and "*" or "") end
    -- slice G: the default Show is Not collected (was All), All the change
    equal(table.concat(names, "|"), "All|Collected|Not collected*", "the Show entries, the chosen marked")
    equal(v.filterFixed, nil, "Show is never fixed")
    TC.BrowserState.SelectClass("all")
    -- fix D F4: All classes is neutral now (this asserted the mark)
    equal(TC.BrowserState.View().filtersChanged, false, "All classes is neutral: no mark")
    TC.BrowserState.SelectClass(9)
    equal(TC.BrowserState.View().filtersChanged, false, "the own class chosen again is the start")
    TC.BrowserState.SetFilter("all")
    v = TC.BrowserState.View()
    equal(v.filtersChanged, true, "Show All differs from the start")
    TC.BrowserState.SelectClass(1)
    TC.BrowserState.NextPage()
    TC.BrowserState.ResetFilters()
    v = TC.BrowserState.View()
    equal(v.filter, "Not collected", "Show back on Not collected")
    equal(v.classes.text, "Warlock", "the class back on the character's")
    equal(v.page, 1, "page 1 after the reset")
    equal(v.filtersChanged, false, "nothing differs after the reset")
    sweep()
    c.advance(10)
    v = TC.BrowserState.View()
    equal(v.filter, "Not collected", "the sweep's Show")
    equal(v.filtersChanged, true, "the sweep's choices are a change")
    TC.BrowserState.ResetFilters()
    v = TC.BrowserState.View()
    equal(tostring(v.forSaleOnly) .. "/" .. v.filter .. "/" .. tostring(v.filtersChanged), "false/Not collected/false",
        "Reset ends For sale only and the sort too")
    for _, e in ipairs(v.sorts) do if e.selected then equal(e.name, "Price: low to high", "the sort back on its default, Price: low to high (slice C)") end end
    equal(#c.ah.sends, 1, "only the sweep's scan was read")
end)

-- slice G: the Show filter's default is Not collected ("bargain start" with
-- the sort's Price: low to high); the stored values are the choices' names.
local function showMarked(v)
    for _, e in ipairs(v.filters) do if e.selected then return e.name end end
end
test("G state: a first run starts on Show Not collected, with no mark", function()
    for _, saved in ipairs({ false, {} }) do
        local what = saved and "an empty saved table" or "no saved table"
        checkState(nil, { saved = saved })
        local v = TC.BrowserState.View()
        equal(v.filter, "Not collected", what .. ": Show")
        equal(showMarked(v), "Not collected", what .. ": the Show entry marked")
        equal(v.filtersChanged, false, what .. ": no mark")
        if saved then equal(saved.show, "notCollected", what .. ": the default written back") end
    end
end)

test("G state: a missing or malformed saved Show loads as Not collected", function()
    for _, show in ipairs({ "none", 42, "Bogus", "Bought, not collected" }) do
        local saved = { scanWhenShown = false, show = show ~= "none" and show or nil }
        checkState(nil, { saved = saved })
        local v = TC.BrowserState.View()
        equal(v.filter, "Not collected", tostring(show) .. ": Show")
        equal(saved.show, "notCollected", tostring(show) .. ": the saved value")
        equal(v.filtersChanged, false, tostring(show) .. ": no mark")
    end
end)

test("G state: a saved Show All or Collected loads as saved and lights the mark", function()
    for _, show in ipairs({ "All", "Collected" }) do
        local saved = { scanWhenShown = false, show = show }
        checkState(nil, { saved = saved })
        local v = TC.BrowserState.View()
        equal(v.filter, show, show .. ": Show as saved")
        equal(saved.show, show == "All" and "all" or "collected", show .. ": the saved value kept, as its value")
        equal(v.filtersChanged, true, show .. ": the mark")
    end
end)

test("G state: Reset filters returns Show to Not collected; the mark is neutral on it", function()
    local saved = { scanWhenShown = false, show = "All" }
    checkState(nil, { saved = saved })
    TC.BrowserState.ResetFilters()
    local v = TC.BrowserState.View()
    equal(v.filter, "Not collected", "Show after Reset filters")
    equal(saved.show, "notCollected", "the saved value after Reset filters")
    equal(v.filtersChanged, false, "no mark after Reset filters")
    TC.BrowserState.SetFilter("collected")
    equal(TC.BrowserState.View().filtersChanged, true, "the mark on Collected")
    TC.BrowserState.SetFilter("notCollected")
    equal(TC.BrowserState.View().filtersChanged, false, "no mark back on Not collected")
end)

-- ledger (slice B): the scan control is "Scan slot" in every state (it was
-- Price this slot, then Scan again), off while its scan runs (hidden
-- before); its sub-line says Not scanned yet (the hint before); with the
-- sweep's choices a slot not scanned offers it too (the sweep view
-- scanned it at once)
test("B state: the scan control starts one scan from the catalogue; then every tile has a price or Not for sale", function()
    local c = bootState()
    TC.BrowserState.Refresh()
    local tiles = TC.BrowserState.View().tiles
    c.ah.listings = { listing("Item " .. (tiles[3].appearance.id * 10 + 1), tiles[3].appearance.id * 10 + 1, 700) }
    local v = TC.BrowserState.View()
    equal(v.statusButton, "Scan slot", "offered in the catalogue")
    equal(v.status, "Not scanned yet", "the sub-line beside it")
    equal(#c.ah.sends, 0, "being shown reads nothing")
    v.statusAction()
    equal(#c.ah.sends, 1, "one scan")
    equal(TC.BrowserState.View().status, "Scanning Head", "the status while it runs")
    equal(TC.BrowserState.View().statusEnabled, false, "off while it runs")
    c.advance(10)
    v = TC.BrowserState.View()
    equal(v.forSaleOnly, false, "still the catalogue")
    for i, tile in ipairs(v.tiles) do
        check(tile.strip == "price" or tile.strip == "not for sale", "tile " .. i .. " priced, got " .. tile.strip)
    end
    equal(v.tiles[3].price, "7s", "the listed tile's price")
    equal(v.status, "Scanned just now", "the age")
    equal(v.statusButton, "Scan slot", "Scan slot once scanned")
    equal(#c.ah.sends, 1, "browses")
    sweep()
    equal(TC.BrowserState.View().statusButton, "Scan slot", "the sweep's choices on a scanned slot")
    TC.BrowserState.SelectSlot("legs")
    v = TC.BrowserState.View()
    equal(v.statusButton .. "/" .. v.status, "Scan slot/Not scanned yet", "offered on a slot not scanned")
    equal(#c.ah.sends, 1, "browses: Scan when shown is off")
end)

test("B state: the flyout's head and body states keep their texts; a found row carries its Buy", function()
    local c, tiles = checkState({ [1] = { 500, 900 } }, { items = { [10062] = { load = "never" } } })
    click(tiles[1])
    c.advance(5)
    click(tiles[1])
    TC.BrowserState.CheckAgain()
    local l = TC.BrowserState.View().list
    equal(l.state, "checking", "checking")
    equal(l.title, "Checking the auction house", "checking title")
    equal(l.foot.age, "Checking", "the foot while checking")
    equal(l.foot.button, "Check again", "Check again shown while checking")
    equal(l.foot.enabled, false, "and off")
    equal(l.collected, false, "not collected")
    c.advance(5)
    l = TC.BrowserState.View().list
    equal(l.title, "2 items, cheapest first", "found summary")
    equal(l.rows[1].forSale, "x1", "the count of a row")
    equal(l.rows[2].forSale, "x2", "the count of the second row")
    check(l.rows[1].buy and l.rows[1].buy.enabled, "a found row's Buy")
    equal(l.foot.enabled, true, "Check again on once checked")
    equal(l.foot.note, "Could not check 1 of 3 items.", "items left out")
    click(tiles[2])
    c.advance(5)
    click(tiles[2])
    l = TC.BrowserState.View().list
    equal(l.state, "not for sale", "not for sale")
    equal(l.text, "No item with this appearance is on the auction house.", "not for sale text")
end)

---------------------------------------------------------------- Layout B, steps 1 to 5 (TC-37): the panel

local function point(w) local p = w.points[1] return p and (p.x .. "," .. p.y) end
local function hover(w)
    GameTooltip.text, GameTooltip.calls.AddLine = nil, nil
    w.scripts.OnEnter(w)
    return GameTooltip.text, GameTooltip.calls.AddLine and GameTooltip.calls.AddLine[1]
end
local function texturePath(w) return w.calls.SetTexture and w.calls.SetTexture[1] end
-- The funnel's reset mark: the 22 square button on it (18 before slice C).
local function markOf(c)
    local funnel = funnelOf(c)
    return find(c, function(w) return w.kind == "Button" and w.parent == funnel and w.width == 22 end)
end
local function arrowsOf(c)
    return findAll(c, function(w) return w.kind == "Button" and w.width == 22 and w.height == 22 and w.calls.SetNormalTexture end)
end
local function wheelMarkOf(c)
    return find(c, function(w) return w.kind == "Frame" and w.width == 16 and w.height == 16 and w.scripts.OnEnter end)
end
-- The wheel mark's textures: the art alone.
local function wheelArts(c)
    local mark = wheelMarkOf(c)
    return findAll(c, function(w) return w.kind == "Texture" and w.parent == mark end)
end

-- ledger (slice B): the two glyph toggles and their assertions (place,
-- size, art, tooltip, ring) are gone with the toggles; the header keeps the
-- slot row, now at x 28, Search and the funnel; the count in the band
test("B whole: the header row: the slot row at the grid's left edge, Search, the funnel; no toggle; the count in the band", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    equal(find(c, function(w) return w.kind == "Button" and w.mode end), nil, "no catalogue or sweep toggle")
    equal(point(slotButtons(c)[1]), "64,-4", "the slot row at x 64, y 4")
    local count = countShown(c)
    equal(point(count), "28,-42", "the count at x 28, y 42")
    equal(point(funnelOf(c)), "743,-4", "the funnel at x 743, y 4")
    -- nothing of the old header
    equal(#findAll(c, function(w) return w.template == "PanelTopTabButtonTemplate" end), 0, "no text tabs")
    equal(#findAll(c, function(w) return (w.kind == "Button" or w.kind == "DropdownButton") and (w.width == 150 or w.width == 138) end),
        0, "no class dropdown and no Filter button")
    check(not find(c, function(w) return w.text and w.text:find("^Filter: ") end), "no Filter text")
    check(not textShown(c, "Head"), "no slot title")
    noErrors(c, "header")
end)

-- ledger (slice B): the toggles became the funnel's choices; what they
-- sent is kept: the catalogue's choices nothing, the sweep's one scan (by
-- the scan control on a slot not scanned), both again on a scanned slot
-- nothing more; the ring and glyph assertions went with the toggles
test("B whole: the catalogue's and the sweep's choices send what All and For sale sent: nothing, or one scan", function()
    local c, tabs = visitTwice()
    for id = 1010, 1030, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    panelCatalogue(c)
    c.advance(10)
    equal(#c.ah.sends, 0, "the catalogue's choices send nothing")
    panelSweep(c)
    c.advance(10)
    equal(#c.ah.sends, 1, "the sweep's choices on a slot not scanned: one scan")
    check(textShown(c, "3 appearances, 3 for sale"), "the sweep's count")
    panelCatalogue(c)
    panelSweep(c)
    panelCatalogue(c)
    c.advance(10)
    equal(#c.ah.sends, 1, "both on a scanned slot: nothing more")
    check(textShown(c, "365 appearances, 3 for sale"), "the catalogue's count after a scan")
    noErrors(c, "toggles")
end)

-- ledger (slice B): saved Show is the default (slice G: Not collected), so
-- the start has no mark; Show Collected sets it and Reset brings it back
test("B whole: the funnel's mark shows while a choice differs; the mark and Reset filters reset; nothing is sent", function()
    local fixture = classFixture(0)
    fixture.saved = { scanWhenShown = false }
    local c, tabs = visitTwice(fixture)
    tabs[1].scripts.OnClick(tabs[1])
    local mark = markOf(c)
    local funnel = funnelOf(c)
    check(mark and not visible(mark), "no mark at the start")
    check(not funnel.highlightLocked, "the funnel's highlight is not held at the start")
    equal(mark.width .. "x" .. mark.height, "22x22", "the mark's size (slice C: 22, was 18)")
    equal(mark.points[1].relativePoint .. " " .. point(mark), "TOPRIGHT 2,-9", "the mark on the funnel's top right corner")
    -- testpass F5: the whole mark inside the panel and below the
    -- panel's top, clear of the frame's border (the panel is 791 wide)
    local fp = funnel.points[1]
    local cx, cy = fp.x + funnel.width + mark.points[1].x, -fp.y - mark.points[1].y
    check(cx - mark.width / 2 < fp.x + funnel.width and cx + mark.width / 2 > fp.x + funnel.width, "slice C: the mark across the funnel's right edge, on its corner")
    check(cx + mark.width / 2 <= 791 - 4, "the mark at least 4 inside the panel's right edge")
    check(cy - mark.height / 2 >= 2, "the mark's top at least 2 below the panel's top")
    local names, choose = classEntries(c)
    choose(names[1])
    -- fix D F4: All classes is neutral (this asserted the mark after it)
    check(not visible(mark), "no mark after All classes")
    check(textShown(c, "7 appearances"), "count under All classes")
    local other
    for _, name in ipairs(names) do if name ~= "All classes" and name ~= "Warlock" then other = other or name end end
    names, choose = classEntries(c)
    choose(other)
    check(visible(mark), "the mark after another class")
    -- slice F, F2: the mark alone says a choice differs; the highlight is never held
    check(not funnel.highlightLocked, "the funnel's highlight is not held while another class is chosen")
    check(c.click(mark), "the mark clicked")
    check(not visible(mark), "the mark gone after the reset")
    check(not funnel.highlightLocked, "the funnel's highlight released after the reset")
    check(textShown(c, "3 appearances"), "count back on Warlock")
    local _, pick = openMenu(c, funnelOf(c))
    -- slice G: the default Show is Not collected, so Collected is the change
    pick("Collected")
    check(visible(mark), "the mark after Show Collected")
    check(not funnel.highlightLocked, "the highlight not held after Show Collected")
    local texts
    texts, pick = openMenu(c, funnelOf(c))
    equal(texts[#texts], "Reset filters", "the menu's last entry")
    check(pick("Reset filters"), "Reset filters chosen")
    check(not visible(mark), "no mark after Reset filters")
    check(not funnel.highlightLocked, "the highlight released after Reset filters")
    equal(markedShow(c), "Not collected", "Show back on Not collected")
    c.advance(5)
    sentNothing(c, "funnel")
    noErrors(c, "funnel")
end)

test("B whole: 24 tiles that never move; the flyout is built on the first tile click and opens beside its tile", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local before = {}
    for i, f in ipairs(frames) do before[i] = point(f) end
    equal(before[9], "0,-128", "tile 9 starts the second row")
    equal(point(frames[1]:GetParent()), "28,-78", "the grid at x 28, y 78")
    equal(itemListFrame(c), nil, "no flyout before the first tile click")
    local function open(i) return openTile(c, frames[i]) end
    local fly = open(1)
    check(fly and visible(fly), "the flyout after the first click")
    equal(fly.width, 232, "232 wide")
    equal(point(fly), "114,-78", "column 1: no room on the left, so right of the tile, 8 from it, held at the grid top")
    local notch = findAll(c, function(w) return w.kind == "Texture" and w.parent == fly and w.calls.SetRotation end)
    equal(#notch, 2, "the notch's two parts")
    equal(notch[1].points[1].relativePoint .. "," .. notch[1].points[1].y, "TOPLEFT,-52", "the notch on the left edge at the tile's middle")
    -- testpass F7: left of the tile whenever it fits inside the panel
    open(3)
    equal(point(fly), "302,-78", "column 3: 24 short of room on the left, so right")
    open(4)
    equal(point(fly), "70,-78", "column 4: left of the tile")
    equal(notch[1].points[1].relativePoint, "TOPRIGHT", "the notch on the right edge")
    open(5)
    equal(point(fly), "164,-78", "column 5: left")
    open(6)
    equal(point(fly), "258,-78", "column 6: left of the tile")
    open(8)
    equal(point(fly), "446,-78", "column 8: left")
    open(9)
    equal(point(fly), "114,-178", "row 2, column 1: right, 28 above the tile")
    open(12)
    equal(point(fly), "70,-178", "row 2, column 4: left")
    local after = {}
    for i, f in ipairs(frames) do after[i] = point(f) end
    equal(table.concat(after, " "), table.concat(before, " "), "no tile moved")
    equal(#findAll(c, function(w) return w.model and w.button and visible(w) end), 24, "24 tiles with the flyout open")
    equal(#findAll(c, function(w) return w.kind == "Frame" and w.width == 232 end), 1, "one flyout frame")
    noErrors(c, "flyout")
end)

test("B whole: a top-row flyout stays below the band of the count text and the weapon type dropdown", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local countText = find(c, function(w) return w.kind == "FontString" and w.points[1] and w.points[1].x == 28 and w.points[1].y == -42 end)
    local weaponBox = find(c, function(w) return w.points[1] and w.points[1].x == 598 and w.points[1].y == -50 end)
    check(countText and weaponBox, "the count text and the weapon type dropdown found")
    -- the count text has no width of its own: it may run to the flyout's far edge
    local bands = { { 28, 42, 1000, 42 + 14 }, { 598, 50 - (weaponBox and weaponBox.height or 22) / 2, 598 + 157, 50 + (weaponBox and weaponBox.height or 22) / 2 } }
    for _, i in ipairs({ 1, 4, 8 }) do
        local fly = openTile(c, frames[i])
        local fx, fy = fly.points[1].x, -fly.points[1].y
        local fx2, fy2 = fx + fly.width, fy + fly.height
        for n, b in ipairs(bands) do
            check(not (fx < b[3] and b[1] < fx2 and fy < b[4] and b[2] < fy2), "column " .. i .. ": the flyout misses band " .. n)
        end
        check(fy >= 78, "column " .. i .. ": the top is not above the grid")
        check(fx >= 0 and fx2 <= 791, "column " .. i .. ": inside the panel")
        c.click(frames[i].button)
    end
    noErrors(c, "top row")
end)

test("B whole: the click event is registered only while the flyout is shown", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local function registered() return #findAll(c, function(w) return w.events.GLOBAL_MOUSE_DOWN end) end
    equal(registered(), 0, "none before the first tile click")
    c.click(frames[2].button)
    equal(registered(), 0, "none while only a check runs")
    c.advance(10)
    c.click(frames[2].button)
    equal(registered(), 1, "one while the flyout is shown")
    c.click(frames[2].button)
    equal(registered(), 0, "none after the flyout closes")
    c.click(frames[2].button)
    equal(registered(), 1, "one again when it reopens")
    c.closeAuction()
    equal(registered(), 0, "none after the auction window closes")
    noErrors(c, "event")
end)

test("B whole: a bottom-row flyout is moved up to end at the grid's bottom; four rows show, the rest scroll", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local itemID = frames[24].appearance.id * 10 + 1
    for n = 1, 6 do c.ah.listings[n] = listing("Item " .. itemID, itemID, n * 100, { itemSuffix = n }) end
    c.click(frames[24].button)
    c.advance(10)
    c.click(frames[24].button)
    local fly = itemListFrame(c)
    equal(fly.height, 66 + 4 * 40 + 28, "head, four rows, foot")
    equal(point(fly), "446,-" .. (438 - fly.height), "column 8, row 3: left, its bottom at y 438")
    local notch = findAll(c, function(w) return w.kind == "Texture" and w.parent == fly and w.calls.SetRotation end)
    equal(notch[1].points[1].y, -(334 + 52 - (438 - fly.height)), "the notch still on the tile's middle")
    local function inFlyout(text)
        return find(c, function(w) return w.text == text and under(w, fly) and visible(w) end) ~= nil
    end
    check(inFlyout("6 items, cheapest first"), "the summary")
    check(inFlyout("1s") and inFlyout("4s") and not inFlyout("5s"), "four rows")
    fly.scripts.OnMouseWheel(fly, -1)
    check(not inFlyout("1s") and inFlyout("5s"), "the wheel over it scrolls its rows")
    equal(TC.BrowserState.View().page, 1, "not the page")
    noErrors(c, "bottom row")
end)

-- A modified click on a flyout row (HandleModifiedItemClick,
-- ItemButtonTemplate.lua:372): two rows of the same item.
local function modifiedClickFlyout(opts)
    local c, tabs = visitTwice(opts)
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local itemID = frames[24].appearance.id * 10 + 1
    c.ah.listings = { listing("Item " .. itemID, itemID, 100, { itemSuffix = 1 }),
        listing("Item " .. itemID, itemID, 200, { itemSuffix = 2 }) }
    c.click(frames[24].button)
    c.advance(10)
    c.click(frames[24].button)
    local fly = itemListFrame(c)
    local rows = findAll(c, function(w) return w.kind == "Frame" and w.parent == fly and w.scripts.OnMouseUp and visible(w) end)
    equal(#rows, 2, "two rows")
    return c, rows
end

test("flyout row: a Shift-click passes the item's C_Item.GetItemInfo link to the handler and does not buy", function()
    local c, rows = modifiedClickFlyout()
    local sends = #c.ah.sends
    c.modifier = "CHATLINK"
    rows[1].scripts.OnMouseUp(rows[1], "LeftButton")
    equal(#c.modifiedClicks, 1, "the handler is called once")
    equal(c.modifiedClicks[1], "link", "with the link GetItemInfo answers")
    check(not TC.Buy.IsOpen(), "no buy dialog")
    equal(#c.ah.sends, sends, "nothing sent")
    c.modifier = "DRESSUP"
    rows[1].scripts.OnMouseUp(rows[1], "LeftButton")
    equal(#c.modifiedClicks, 2, "a Ctrl-click goes to the handler too")
    noErrors(c, "shift-click")
end)

test("flyout row: with no link at all, or without the handler, a modified click does nothing and raises nothing", function()
    local c, rows = modifiedClickFlyout()
    local getItemInfo = C_Item.GetItemInfo
    C_Item.GetItemInfo = function() return nil end
    c.modifier = "CHATLINK"
    local ok, err = pcall(rows[2].scripts.OnMouseUp, rows[2], "LeftButton")
    C_Item.GetItemInfo = getItemInfo
    check(ok, "no error without a link: " .. tostring(err))
    equal(#c.modifiedClicks, 0, "the handler is not called")
    local handler = HandleModifiedItemClick
    HandleModifiedItemClick = nil
    ok, err = pcall(rows[1].scripts.OnMouseUp, rows[1], "LeftButton")
    HandleModifiedItemClick = handler
    check(ok, "no error without the handler: " .. tostring(err))
    equal(#c.modifiedClicks, 0, "and it is not called")
    noErrors(c, "no link")
end)

test("flyout row: a click without a modifier, or with another button, leaves the handler alone", function()
    local c, rows = modifiedClickFlyout()
    rows[1].scripts.OnMouseUp(rows[1], "LeftButton")
    c.modifier = "CHATLINK"
    rows[1].scripts.OnMouseUp(rows[1], "RightButton")
    equal(#c.modifiedClicks, 0, "the handler is not called")
    check(not TC.Buy.IsOpen(), "no buy dialog")
    noErrors(c, "plain click")
end)

-- The item tooltip of a flyout row and of the Buy window.
do
local function enter(frame) frame.scripts.OnEnter(frame) end
local function leave(frame) frame.scripts.OnLeave(frame) end
-- what GameTooltip shows for the frame, nil when nothing
local function tip(frame)
    return GameTooltip:IsShown() and GameTooltip:GetOwner() == frame and GameTooltip.showing or nil
end
-- the hovered line of the open Buy window
local function buyItem(c)
    return find(c, function(w) return w.kind == "Frame" and w.scripts.OnEnter and under(w, dialogOf(c)) end)
end

test("item tooltip: pointing at a flyout row shows that row's item, suffix included; leaving hides it; nothing is sent", function()
    local c, rows = modifiedClickFlyout()
    local id = TC.BrowserState.View().list.rows[1].itemID
    local sends, searches = #c.ah.sends, #c.ah.searches
    equal(rows[1].icon.calls.SetTexture[1], 100000 + id, "the row's icon")
    enter(rows[1])
    equal(tip(rows[1]), "key " .. id .. ":0:1", "the first row's suffix")
    leave(rows[1])
    equal(GameTooltip:IsShown(), false, "hidden on leaving")
    c.ah.sampleLinks[id .. ":2"] = "|Hitem:" .. id .. "::::::2|h[Item of the Owl]|h"
    enter(rows[2])
    equal(tip(rows[2]), c.ah.sampleLinks[id .. ":2"], "the second row's sample link, as Blizzard's rows")
    check(rows[2].highlight:IsShown(), "the row's highlight still shows")
    check(visible(itemListFrame(c)), "the flyout stays open")
    c.advance(5)
    equal(#c.ah.sends, sends, "browses")
    equal(#c.ah.searches, searches, "searches")
    noErrors(c, "row tooltip")
end)

test("flyout row: a long item name stays on one line and does not wrap onto the price line", function()
    local items = {}
    local c, tabs = visitTwice({ items = items })
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local itemID = frames[24].appearance.id * 10 + 1
    items[itemID] = { name = "Glimmering Mail Boots of the Owl", quality = 2, bindType = 2, subType = "Mail", classID = 4, subClassID = 3 }
    c.ah.listings = { listing("Glimmering Mail Boots of the Owl", itemID, 100, { itemSuffix = 1 }) }
    c.click(frames[24].button)
    c.advance(10)
    c.click(frames[24].button)
    local fly = itemListFrame(c)
    local row = findAll(c, function(w) return w.kind == "Frame" and w.parent == fly and w.scripts.OnMouseUp and visible(w) end)[1]
    local name = find(c, function(w) return w.kind == "FontString" and w.parent == row and w.text == "Glimmering Mail Boots of the Owl" end)
    check(name, "the row shows the long name")
    -- the fake measures a wrapped line count from the width alone (24 here),
    -- so the check is the call that stops the wrapping
    check(name:GetStringHeight() > 12 and name.calls.SetWordWrap and name.calls.SetWordWrap[1] == false,
        "the name is wider than its box, so it must not wrap")
    noErrors(c, "long name")
end)

test("item tooltip: a row reused for another item shows the new one; a closed flyout or tab leaves none", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local id = frames[24].appearance.id * 10 + 1
    for n = 1, 6 do c.ah.listings[n] = listing("Item " .. id, id, n * 100, { itemSuffix = n }) end
    c.click(frames[24].button)
    c.advance(10)
    c.click(frames[24].button)
    local fly = itemListFrame(c)
    local row = findAll(c, function(w) return w.parent == fly and w.scripts.OnMouseUp and visible(w) end)[1]
    enter(row)
    equal(tip(row), "key " .. id .. ":0:1", "the first item")
    local sets = GameTooltip.sets
    fly.scripts.OnUpdate(fly, 20)
    equal(GameTooltip.sets, sets, "a redraw of the same item leaves the tooltip alone")
    fly.scripts.OnMouseWheel(fly, -1)
    equal(tip(row), "key " .. id .. ":0:2", "the item scrolled under the pointer")
    c.click(frames[24].button)
    check(not visible(fly), "the flyout closed")
    equal(GameTooltip:IsShown(), false, "no tooltip with the flyout closed")
    c.click(frames[24].button)
    equal(GameTooltip:IsShown(), false, "none when it opens again")
    enter(row)
    check(tip(row), "shown again")
    c.closeAuction()
    equal(GameTooltip:IsShown(), false, "none with the auction house closed")
    noErrors(c, "reused row")
end)

test("item tooltip: a row of an item not for sale shows the item itself", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local id = frames[2].appearance.id * 10 + 1
    c.click(frames[2].button)
    c.advance(10)
    c.click(frames[2].button)
    equal(TC.BrowserState.View().list.state, "not for sale", "not for sale")
    local fly = itemListFrame(c)
    local row = findAll(c, function(w) return w.parent == fly and w.scripts.OnMouseUp and visible(w) end)[1]
    enter(row)
    equal(tip(row), "id " .. id, "the item by its id")
    noErrors(c, "not for sale")
end)

test("item tooltip: the Buy window shows the item variant, then the very auction offered; closing it hides the tooltip", function()
    local owl = "|Hitem:501::::::7|h[Willow Boots of the Owl]|h"
    local c = buyWhole({ results = { auction(8, 900, { itemLink = "|Hitem:501|h[dearer]|h" }), auction(7, 500, { itemLink = owl }) } })
    c.click(rowBuy(c))
    local item, searches = buyItem(c), nil
    enter(item)
    equal(tip(item), "key 501:0:0", "the variant while it looks for the auction")
    equal(dialogOf(c).icon.calls.SetTexture[1], 100501, "the icon")
    c.advance(0.6)
    equal(tip(item), owl, "the cheapest auction's own link")
    searches = #c.ah.searches
    leave(item)
    equal(GameTooltip:IsShown(), false, "hidden on leaving")
    enter(item)
    c.advance(2)
    equal(#c.ah.searches, searches, "pointing at it searches nothing")
    c.click(dialogOf(c).closeButton)
    equal(GameTooltip:IsShown(), false, "hidden with the window")
    equal(#c.ah.bids, 0, "bids")
    noErrors(c, "buy tooltip")
end)

test("item tooltip: without data, or without the client's calls, nothing raises; the data's arrival shows it", function()
    local c = buyWhole()
    local fly = itemListFrame(c)
    local row = findAll(c, function(w) return w.parent == fly and w.scripts.OnMouseUp and visible(w) end)[1]
    local getIcon = C_Item.GetItemIconByID
    C_Item.GetItemIconByID = nil
    c.noTooltipData = true
    enter(row)
    equal(tip(row), nil, "no data, no tooltip")
    c.fire("ITEM_KEY_ITEM_INFO_RECEIVED", 501)
    c.advance(0.1)
    equal(row.icon.calls.SetTexture[1], "Interface\\Icons\\INV_Misc_QuestionMark", "no icon yet")
    C_Item.GetItemIconByID, c.noTooltipData = getIcon, nil
    c.fire("ITEM_KEY_ITEM_INFO_RECEIVED", 501)
    c.advance(0.1)
    equal(tip(row), "key 501:0:0", "shown once the data is there")
    equal(row.icon.calls.SetTexture[1], 100501, "and the icon")
    leave(row)
    for _, name in ipairs({ "SetItemKey", "SetOwner", "GetOwner" }) do
        local old = GameTooltip[name]
        GameTooltip[name] = function() error("fake: " .. name .. " failed") end
        enter(row)
        leave(row)
        GameTooltip[name] = old
    end
    local tooltip = GameTooltip
    GameTooltip = nil
    local ok, err = pcall(function()
        enter(row)
        leave(row)
        openDialog(c)
        enter(buyItem(c))
        c.click(dialogOf(c).closeButton)
    end)
    GameTooltip = tooltip
    check(ok, "no GameTooltip: " .. tostring(err))
    noErrors(c, "missing calls")
end)
end

test("B whole: a second click on the open tile, the close mark, Escape, a click outside, an arrow and the wheel close the flyout", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local function open()
        c.click(frames[2].button)
        local fly = itemListFrame(c)
        check(fly and visible(fly), "open")
        return fly
    end
    c.click(frames[2].button)
    c.advance(10)
    local sends = #c.ah.sends
    local fly = open()
    c.click(frames[2].button)
    check(not visible(fly), "closed by a second click on its tile")
    open()
    local close = find(c, function(w) return w.kind == "Button" and w.parent == fly and w.width == 20 end)
    c.click(close)
    check(not visible(fly), "closed by the close mark")
    open()
    local key = c.key("W")
    equal(key.passed, true, "another key passes on")
    key = c.key("ESCAPE")
    check(not visible(fly), "closed by Escape")
    equal(key.kept, true, "Escape kept by the flyout")
    check(AuctionHouseFrame:IsShown(), "the auction window stays open")
    equal(#c.escHandlers, 0, "no game menu Escape handler")
    open()
    fly.mouseOver = true
    c.fire("GLOBAL_MOUSE_DOWN", "LeftButton")
    check(visible(fly), "a click on the flyout keeps it")
    fly.mouseOver = false
    frames[5].button.mouseOver = true
    c.fire("GLOBAL_MOUSE_DOWN", "LeftButton")
    check(visible(fly), "a press on a tile is the tile's")
    frames[5].button.mouseOver = false
    c.fire("GLOBAL_MOUSE_DOWN", "RightButton")
    check(visible(fly), "a right-button press outside keeps it")
    c.fire("GLOBAL_MOUSE_DOWN", "LeftButton")
    check(not visible(fly), "closed by a left click outside")
    open()
    local arrows = arrowsOf(c)
    c.click(arrows[2])
    check(not visible(fly), "closed by the next arrow")
    c.click(arrows[1])
    open()
    frames[1]:GetParent().scripts.OnMouseWheel(frames[1]:GetParent(), -1)
    check(not visible(fly), "closed by the wheel")
    equal(#c.ah.sends, sends, "closing and opening on a kept result read nothing")
    noErrors(c, "closing")
end)

test("B whole: in combat the flyout takes no key, so Escape goes to the game", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local fly = openTile(c, tileFrames(c)[1])
    c.enterCombat()
    equal(fly.keyboard, false, "keyboard released when combat starts")
    local key = c.key("ESCAPE")
    equal(key.passed, true, "Escape passed on")
    equal(c.propagateInCombat, 0, "no propagation call in combat")
    noErrors(c, "combat")
end)

test("B whole: the flyout's rows carry the price beside Buy; every body state answers its texts on screen", function()
    local c = buyWhole()
    local fly = itemListFrame(c)
    local buy = rowBuy(c)
    check(buy and visible(buy), "Buy on the found row")
    local price = find(c, function(w) return w.kind == "FontString" and w.parent == buy:GetParent() and w.text == "5s" end)
    check(price, "the row's price")
    equal(price.points[1].point .. ">" .. price.points[1].relativePoint, "RIGHT>LEFT", "the price's right edge on Buy's left")
    equal(price.points[1].relativeTo, buy, "the price beside Buy")
    check(textShown(c, "x1"), "the row's count")
    check(textShown(c, "1 item, cheapest first"), "found")
    check(textShown(c, "Checked just now") and textShown(c, "Check again"), "the foot")
    local again = find(c, function(w) return w.kind == "Button" and w.text == "Check again" and visible(w) end)
    c.click(again)
    check(textShown(c, "Checking the auction house") and textShown(c, "Checking"), "checking, in the summary and the foot")
    equal(again.enabled, false, "Check again off while checking")
    c.advance(10)
    c.ah.listings = {}
    c.click(c.frames[2].button)
    c.advance(10)
    c.click(c.frames[2].button)
    check(textShown(c, "Not for sale right now"), "not for sale")
    check(textShown(c, "No item with this appearance is on the auction house."), "its text")
    check(textShown(c, "Ivy Boots"), "the item looked up")
    c.ah.silent = true
    c.click(find(c, function(w) return w.kind == "Button" and w.text == "Check again" and visible(w) end))
    c.advance(20)
    check(textShown(c, "The auction house did not answer."), "could not check")
    equal(fly.width, 232, "the same flyout")
    noErrors(c, "bodies")
end)

test("B whole: the wheel mark before the page text with its tooltip, the arrows' tooltip; no hint with one page", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local mark = wheelMarkOf(c)
    check(mark and visible(mark), "the wheel mark shown")
    local pageText = find(c, function(w) return w.text == "Page 1 / 16" end)
    equal(mark.points[1].relativeTo, pageText, "beside the page text")
    equal(mark.points[1].point .. ">" .. mark.points[1].relativePoint, "RIGHT>LEFT", "before it")
    local arts = wheelArts(c)
    equal(#arts, 1, "the art alone")
    equal(texturePath(arts[1]), "Interface\\AddOns\\TransmogChecker\\Media\\wheel", "the wheel art")
    equal((hover(mark)), "Mouse wheel over the tiles turns pages", "the mark's tooltip")
    -- testpass F2: the page text itself shows the same tooltip
    local over = find(c, function(w) return w.kind == "Frame" and w.scripts.OnEnter and w ~= mark and w.points[1]
        and w.points[1].relativeTo == pageText end)
    check(over, "a hover frame over the page text")
    equal(over.points[1].point .. " " .. over.points[2].point, "TOPLEFT BOTTOMRIGHT", "covering the page text")
    equal(over.points[2].relativeTo, pageText, "both corners on the page text")
    equal((hover(over)), "Mouse wheel over the tiles turns pages", "the page text's tooltip")
    check(over.calls.EnableMouse and over.calls.EnableMouse[1] == true, "it takes the pointer")
    over.scripts.OnLeave(over)
    check(not GameTooltip:IsShown(), "the tooltip hides when the pointer leaves")
    local arrows = arrowsOf(c)
    local title, line = hover(arrows[2])
    equal(title .. " / " .. line, "Next page / Mouse wheel over the tiles turns pages too.", "the next arrow's tooltip")
    equal((hover(arrows[1])), "Previous page", "the previous arrow's tooltip")
    c.click(arrows[2])
    c.click(arrows[2])
    check(textShown(c, "Page 3 / 16"), "the arrows turned the pages")
    local grid = tileFrames(c)[1]:GetParent()
    grid.scripts.OnMouseWheel(grid, -1)
    check(textShown(c, "Page 4 / 16"), "the wheel still turns pages")
    TC.BrowserState.SetFilter("collected")
    check(not visible(mark), "no hint with one page")
    c.advance(5)
    sentNothing(c, "paging")
    noErrors(c, "wheel")
end)

-- ledger (slice B): the scan control is "Scan slot" (was Price this slot,
-- then Scan again) and stays offered once scanned; its sub-line is "Not
-- scanned yet" (the hint before); "still the catalogue" is For sale only off
test("B whole: Scan slot at x 28 starts one scan from the catalogue; every tile then has a price or Not for sale", function()
    local c, tabs = visitTwice()
    for id = 1010, 1030, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    TC.BrowserState.SetFilter("all")
    c.advance(5)
    equal(#c.ah.sends, 0, "shown, it sends nothing")
    local offer = scanControl(c)
    check(offer, "Scan slot shown")
    equal(offer.width .. "x" .. offer.height, "110x20", "its size")
    equal(point(offer), "28,-443", "at the grid's left edge on the status line")
    local hint = find(c, function(w) return w.text == "Not scanned yet" end)
    equal(point(hint), "144,-441", "the sub-line after it")
    equal((hover(offer)), "Scans this slot's items on the auction house now.", "its tooltip, the same in every state")
    check(c.click(offer), "clicked")
    c.advance(30)
    equal(#c.ah.sends, 1, "one scan")
    equal(TC.BrowserState.View().forSaleOnly, false, "still the catalogue")
    for i, f in ipairs(tileFrames(c)) do
        if visible(f) then
            check((f.price.text or "") ~= "" or f.notForSale.text == "Not for sale", "tile " .. i .. " priced")
        end
    end
    check(textShown(c, "Scanned just now") and scanControl(c), "the age and Scan slot")
    equal(point(find(c, function(w) return w.text == "Scanned just now" end)), "144,-441", "the age after the button")
    noErrors(c, "scan slot")
end)

-- ledger (slice B): one button, Scan slot, in every state, also while a
-- scan runs (off then; it was hidden and the text moved to the grid's
-- edge); the sweep view is the funnel's sweep choices; the scan on a slot
-- change is Scan when shown's
test("C1: the status row: its button on the grid's left edge, in one place and one width in every state; the text after it", function()
    local c, tabs = visitTwice()
    for id = 1010, 1030, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    local grid = tileFrames(c)[1]:GetParent()
    local gridX = grid.points[1].x
    local function textAt(text)
        local w = find(c, function(w) return w.kind == "FontString" and w.text == text end)
        return w and w.points[1].x
    end
    local offer = scanControl(c)
    local where, width = point(offer), offer.width
    equal(offer.points[1].x, gridX, "before a scan: the button at the grid's left edge")
    equal(point(countShown(c)), gridX .. ",-42", "the count text at the same x")
    equal(textAt("Not scanned yet"), gridX + width + 6, "before a scan: the text after the button")
    c.click(offer)
    c.advance(30)
    local again = scanControl(c)
    equal(point(again), where, "after a scan: the same place")
    equal(again.width, width, "after a scan: the same width")
    check(textAt("Scanned just now") > gridX + width, "after a scan: the text after the button")
    panelSweep(c)
    again = scanControl(c)
    equal(point(again), where, "in the sweep view after a scan: the same place")
    equal(again.width, width, "in the sweep view after a scan: the same width")
    check(textAt("Scanned just now") > gridX + width, "in the sweep view: the text after the button")
    -- while a scan runs: the same button, off, the text after it
    funnelPick(c, "Scan prices when the tab opens")
    TC.BrowserState.SelectSlot("legs")
    again = scanControl(c)
    equal(point(again), where, "while the scan runs: the same place")
    equal(again.enabled, false, "while the scan runs: off")
    equal(textAt("Scanning Legs"), gridX + width + 6, "while the scan runs: the text after the button")
    noErrors(c, "status row")
end)

test("testpass F3, F4: room between the band and the grid; the bottom row clear of the panel's bottom; the count as wide as its text", function()
    local PANEL_HEIGHT = 469
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local grid = tileFrames(c)[1]:GetParent()
    local gridTop = -grid.points[1].y
    local gridBottom = gridTop + grid.height
    equal(grid.height, 3 * 104 + 2 * 24, "the grid keeps its three rows")
    -- the band (the count and the weapon type dropdown) under the header row (y 4 to 35)
    local weapon, count = selector(c, 157), countShown(c)
    local bandTop, bandBottom = -weapon.points[1].y - weapon.height / 2, -weapon.points[1].y + weapon.height / 2
    check(bandTop >= 35 and -count.points[1].y >= 35, "the band below the header row")
    check(gridTop - bandBottom >= 15, "at least 15 between the band and the grid, got " .. (gridTop - bandBottom))
    local inset = find(c, function(w) return w.template == "CollectionsBackgroundTemplate" end)
    local insetTop = -inset.points[1].y
    check(insetTop >= bandBottom and gridTop - insetTop >= 12, "the inset's edge between the band and the grid, 12 above the tiles")
    equal(count.width, nil, "the count has no width of its own: it is as wide as its text")
    -- the bottom row: the scan control and the arrows on one line, both clear of the bottom
    -- ledger (slice B): the scan control's one label and its sub-line
    local offer = find(c, function(w) return w.kind == "Button" and w.text == "Scan slot" end)
    local paging = find(c, function(w) return w.kind == "Frame" and w.width == 200 and w.height == 24 end)
    local offerTop, pagingTop = -offer.points[1].y, -paging.points[1].y
    local arrow = arrowsOf(c)[2]
    equal(offerTop + offer.height / 2, pagingTop + paging.height / 2, "the scan control and the arrows on one centre line")
    check(PANEL_HEIGHT - (offerTop + offer.height) >= 6, "the scan control at least 6 above the panel's bottom")
    check(PANEL_HEIGHT - (pagingTop + paging.height / 2 + arrow.height / 2) >= 5, "the arrows at least 5 above the panel's bottom")
    local hint = find(c, function(w) return w.text == "Not scanned yet" end)
    check(-hint.points[1].y >= gridBottom and -hint.points[1].y + hint.height <= PANEL_HEIGHT - 4, "the hint inside the bottom row")
    check(offerTop >= gridBottom + 3, "the bottom row under the grid")
    noErrors(c, "layout")
end)

test("C2: the page text keeps the width of its widest form, so turning from page 9 to page 10 of 11 moves nothing", function()
    local c, tabs = visitTwice({ appearances = Fake.appearances(250, 0) })
    tabs[1].scripts.OnClick(tabs[1])
    local function pageText()
        return find(c, function(w) return w.kind == "FontString" and w.text and w.text:find("^Page %d") end)
    end
    local text, mark = pageText(), wheelMarkOf(c)
    check(textShown(c, "Page 1 / 11"), "eleven pages")
    for _ = 1, 8 do TC.BrowserState.NextPage() end
    check(textShown(c, "Page 9 / 11"), "page 9")
    local width, textPoint, markPoint = text.width, point(text), point(mark)
    local probe = text:GetParent():CreateFontString()
    probe:SetText("Page 11 / 11")
    -- testpass F1: one line, never wrapped, with room to spare for a digit
    -- wider than the widest form's
    equal(width, probe:GetStringWidth() + 4, "the width is that of the widest form and 4 more")
    equal(text.calls.SetWordWrap and text.calls.SetWordWrap[1], false, "the page text never wraps")
    TC.BrowserState.NextPage()
    check(textShown(c, "Page 10 / 11"), "page 10")
    equal(text.width, width, "the page text's width is unchanged")
    equal(point(text), textPoint, "its place is unchanged")
    equal(point(mark), markPoint, "the wheel mark's place is unchanged")
    equal(mark.points[1].relativeTo, text, "the mark stays on the text")
    noErrors(c, "page text")
end)

test("C3: the paging group ends at the grid's right edge, in the catalogue and in the sweep view", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local grid = tileFrames(c)[1]:GetParent()
    local function ends(what)
        local paging = find(c, function(w) return w.kind == "Frame" and w.width == 200 and w.height == 24 end)
        equal(paging.points[1].point .. ">" .. paging.points[1].relativePoint, "TOPRIGHT>TOPRIGHT", what .. ": anchored by its right edge")
        equal(paging.points[1].x, -grid.points[1].x, what .. ": the panel's right inset is the grid's left inset")
        local arrow = arrowsOf(c)[2]
        equal(arrow.points[1].relativeTo, paging, what .. ": the last arrow on the group")
        equal(arrow.points[1].point .. ">" .. arrow.points[1].relativePoint .. " " .. arrow.points[1].x, "RIGHT>RIGHT 0",
            what .. ": its right edge on the group's")
    end
    ends("catalogue")
    -- ledger (slice B): the sweep view is the funnel's sweep choices
    panelSweep(c)
    c.advance(10)
    ends("sweep view")
    noErrors(c, "paging edge")
end)

test("head: the summary line sits right of the icon under the type line, in the head, and the first row starts under the head", function()
    local c = buyWhole()
    local fly = itemListFrame(c)
    local function inFly(text)
        return find(c, function(w) return w.text == text and w.kind == "FontString" and under(w, fly) and visible(w) end)
    end
    local summary, typeText = inFly("1 item, cheapest first"), inFly("Head, Cloth")
    check(summary and typeText, "the summary and the type line")
    local anchor = summary.points[1]
    equal(anchor.relativeTo, typeText, "anchored to the type line")
    equal(anchor.point .. ">" .. anchor.relativePoint, "TOPLEFT>BOTTOMLEFT", "under it")
    equal(anchor.x, 0, "at its left edge")
    equal(typeText.points[1].x, 10 + 32 + 8, "8 right of the 32 wide icon border")
    equal(summary.width, 232 - typeText.points[1].x - 28, "wrapping before the close mark")
    local row = rowBuy(c):GetParent()
    equal(point(row), "10,-66", "the first row starts right under the 66 high head")
    equal(fly.height, 66 + 40 + 28, "head, one row, foot: 134 high, 18 less than with the summary band")
    noErrors(c, "head")
end)

test("B whole: a click checks without opening; the strip reads, then prices; the gold border marks the open tile only; No answer", function()
    local c, tabs = visitTwice()
    local id = 1006 * 10 + 1
    c.ah.listings = { listing("Item " .. id, id, 500) }
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    local function gold(f) return visible(f.openGlow) end
    c.click(frames[1].button)
    equal(itemListFrame(c), nil, "no flyout")
    check(visible(frames[1].bar), "the strip shows the reading state")
    check(not gold(frames[1]), "no gold border while it checks")
    c.click(frames[1].button)
    check(visible(frames[1].bar), "a click while it checks does nothing")
    c.advance(10)
    check(not visible(frames[1].bar), "the reading state ends")
    equal(itemListFrame(c), nil, "no flyout after the check")
    check((frames[1].price.text or "") ~= "", "the strip prices")
    check(not gold(frames[1]), "no gold border without the flyout")
    c.click(frames[1].button)
    check(visible(itemListFrame(c)) and gold(frames[1]), "a click on the result opens the flyout, with the gold border")
    c.ah.fail = true
    c.click(frames[2].button)
    check(not visible(itemListFrame(c)) and not gold(frames[1]) and not gold(frames[2]), "a click on an unchecked tile closes it, no gold border")
    c.advance(10)
    equal(frames[2].notForSale.text, "No answer", "could not check: No answer on the strip")
    equal(itemListFrame(c) ~= nil and visible(itemListFrame(c)), false, "no flyout by itself")
    c.ah.fail = false
    c.click(frames[2].button)
    check(visible(frames[2].bar) and frames[2].notForSale.text == "", "a click on it checks again")
    noErrors(c, "click rules")
end)

test("B whole: the tab, both toggles on a scanned slot, the funnel, paging and flyouts on kept results send nothing", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    c.click(frames[1].button)
    c.advance(10)
    -- ledger (slice B): the toggles are the funnel's sweep and catalogue choices
    panelSweep(c)
    c.advance(10)
    local sends, searches, more = #c.ah.sends, #c.ah.searches, #c.ah.more
    panelCatalogue(c)
    panelSweep(c)
    panelCatalogue(c)
    local _, choose = openMenu(c, funnelOf(c))
    choose("All")
    local names
    names, choose = classEntries(c)
    choose(names[1])
    local arrows = arrowsOf(c)
    c.click(arrows[2])
    c.click(arrows[1])
    local grid = frames[1]:GetParent()
    grid.scripts.OnMouseWheel(grid, -1)
    grid.scripts.OnMouseWheel(grid, 1)
    TC.BrowserState.ResetFilters()
    c.click(frames[1].button)
    c.click(frames[1].button)
    c.click(frames[1].button)
    c.fire("GLOBAL_MOUSE_DOWN", "LeftButton")
    c.advance(60)
    equal(#c.ah.sends, sends, "browses")
    equal(#c.ah.more, more, "page requests")
    equal(#c.ah.searches, searches, "searches")
    noErrors(c, "zero sends")
end)

test("B whole: without the icon and menu templates and the atlases every control is still there and works", function()
    -- ledger (slice D2): the funnel's Media file fails too, so no art is left
    local c, tabs = visitTwice({ appearances = manySlots(), noMenuTemplates = true, noAtlases = true,
        noTemplates = { UIPanelCloseButton = true, SpinnerTemplate = true },
        missingFiles = { ["Interface\\AddOns\\TransmogChecker\\Media\\funnel"] = true } })
    tabs[1].scripts.OnClick(tabs[1])
    -- ledger (slice B): the toggles' fallbacks went with the toggles; the
    -- sweep toggle's scan is the scan control's
    local funnel = funnelOf(c)
    check(funnel and visible(funnel), "the funnel")
    equal(funnel.text, "Filter", "without the art it reads Filter")
    local _, choose = openMenu(c, funnel)
    -- ledger (slice B): All is the default Show now, so Collected sets the mark
    check(choose("Collected"), "Show Collected through the list")
    local mark = markOf(c)
    check(visible(mark), "the mark")
    c.click(mark)
    check(not visible(mark), "the mark resets")
    check(wheelMarkOf(c) and visible(wheelMarkOf(c)), "the wheel mark")
    local frames = tileFrames(c)
    local fly = openTile(c, frames[1])
    check(fly and visible(fly), "the flyout")
    local close = find(c, function(w) return w.kind == "Button" and w.parent == fly and w.width == 20 end)
    c.click(close)
    check(not visible(fly), "its bare close mark closes it")
    c.advance(10)
    local sends = #c.ah.sends
    c.click(scanControl(c))
    c.advance(10)
    equal(#c.ah.sends, sends + 1, "the scan control scans")
    noErrors(c, "fallbacks")
end)

---------------------------------------------------------------- Visual pass, second slice and the tile tooltip (TC-36, TC-35)

-- Two Head appearances: 1 with three items of different source types, the
-- Vendor one collected and the Quest one loading 1 s after it is asked for;
-- 2 with one item. Shown under the Filter All.
local function tipFixture(extra)
    local opts = {
        appearances = { { id = 1, uiOrder = 2, sources = { 11, 12, 13 }, sourceTypes = { 4, 3, 2 }, collectedSource = 12,
            classes = { [9] = true } },
            { id = 2, uiOrder = 1, sources = { 21 }, sourceTypes = { 3 }, classes = { [9] = true } } },
        sourceItems = { [11] = 501, [12] = 502, [13] = 503, [21] = 601 },
        items = { [501] = { name = "Abjurer's Boots", quality = 2, bindType = 2, subType = "Cloth" },
            [502] = { name = "Felcloth Boots", quality = 3, bindType = 2, subType = "Cloth" },
            [503] = { name = "Cowl of Dusk", quality = 2, bindType = 2, subType = "Cloth", load = 1 },
            [601] = { name = "Patchwork Shoes", quality = 1, bindType = 2, subType = "Cloth" } },
        realSortSources = true,
    }
    for k, v in pairs(extra or {}) do opts[k] = v end
    local c, tabs = visitTwice(opts)
    tabs[1].scripts.OnClick(tabs[1])
    TC.BrowserState.SetFilter("all")
    return c, tileFrames(c)
end
local function enter(frame) frame.button.scripts.OnEnter(frame.button) end
local function leave(frame) frame.button.scripts.OnLeave(frame.button) end
local function tipText(c) return table.concat(c.tooltipTexts(), "\n") end
local function requested(c, itemID)
    local n = 0
    for _, id in ipairs(c.loadRequests) do if id == itemID then n = n + 1 end end
    return n
end

test("TC-36 strip: no result answers no strip; price, not for sale, reading and no answer answer theirs", function()
    local c = checkState({ [1] = { 500 } })
    local tiles = TC.BrowserState.View().tiles
    equal(tiles[1].strip, nil, "no result: no strip")
    click(tiles[1])
    equal(tileOf(tiles[1].appearance.id).strip, "bar", "reading")
    c.advance(10)
    equal(tileOf(tiles[1].appearance.id).strip, "price", "a price")
    click(tiles[2])
    c.advance(10)
    equal(tileOf(tiles[2].appearance.id).strip, "not for sale", "not for sale")
    c.ah.fail = true
    click(tiles[3])
    c.advance(10)
    equal(tileOf(tiles[3].appearance.id).strip, "no answer", "no answer")
end)

test("TC-36 strip: the plate draws only once something is known; the tile and the model keep their box", function()
    local c, tabs = visitTwice()
    local id = 1006 * 10 + 1
    c.ah.listings = { listing("Item " .. id, id, 500) }
    tabs[1].scripts.OnClick(tabs[1])
    local f = tileFrames(c)[1]
    local function box() return f.width .. "x" .. f.height .. " " .. f.model.width .. "x" .. f.model.height .. " " .. point(f.model) end
    local before = box()
    check(not visible(f.strip) and not visible(f.stripLine), "no plate while nothing is known")
    c.click(f.button)
    check(visible(f.strip) and visible(f.bar), "the plate and the bar while it reads")
    c.advance(10)
    check(visible(f.strip) and (f.price.text or "") ~= "", "the plate with the price")
    equal(box(), before, "tile and model box with the strip")
    equal(before, "78x104 76x82 1,-1", "the tile 78 x 104, the model 76 x 82 at 1, -1")
    check(f.strip.calls.SetGradient ~= nil, "the plate is a gradient")
    noErrors(c, "strip")
end)

test("TC-36 markers: collected, open and hover each show their own art; collected and open show both", function()
    local c, frames = tipFixture()
    c.ah.listings = { listing("Abjurer's Boots", 501, 500), listing("Patchwork Shoes", 601, 700) }
    local col, other = frames[1], frames[2]
    equal(col.edge.calls.SetAtlas[1], "transmog-wardrobe-border-collected", "collected: the bright border")
    check(visible(col.check), "collected: the check")
    check(not visible(col.openGlow) and not visible(col.hoverGlow), "collected: no open or hover glow")
    equal(other.edge.calls.SetAtlas[1], "transmog-wardrobe-border-uncollected", "not collected: the dim border")
    check(not visible(other.check), "not collected: no check")
    equal(other.edge.sublevel, -1, "the border on OVERLAY -1")
    equal(other.openGlow.calls.SetAtlas[1], "transmog-wardrobe-border-selected", "the open art")
    equal(other.hoverGlow.calls.SetAtlas[1], "transmog-wardrobe-border-highlighted", "the hover art")
    -- open
    c.click(other.button)
    c.advance(10)
    c.click(other.button)
    check(visible(other.openGlow) and not visible(other.hoverGlow) and not visible(other.check), "open: the open glow only")
    -- hover
    enter(col)
    check(visible(col.hoverGlow) and not visible(col.openGlow), "hover: the hover glow only")
    leave(col)
    check(not visible(col.hoverGlow), "the hover ends when the pointer leaves")
    -- collected and open
    c.click(col.button)
    c.advance(10)
    c.click(col.button)
    check(visible(col.openGlow) and visible(col.check), "collected and open: the open glow and the check")
    equal(col.edge.calls.SetAtlas[1], "transmog-wardrobe-border-collected", "collected and open: the bright border")
    noErrors(c, "markers")
end)

test("TC-36 markers: the hover state and the tooltip end when the page turns", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local f = tileFrames(c)[3]
    enter(f)
    check(visible(f.hoverGlow) and GameTooltip:IsShown(), "hovered, with the tooltip")
    equal(GameTooltip.owner, f.button, "the tooltip's owner")
    equal(GameTooltip.anchor, "ANCHOR_TOP", "anchored above its tile (slice C)")
    TC.BrowserState.NextPage()
    check(not visible(f.hoverGlow), "the hover ends on a page turn")
    check(not GameTooltip:IsShown(), "the tooltip hides on a page turn")
    noErrors(c, "page turn")
end)

test("TC-35 tooltip: items in Collections' order with sources, collected marked, a name that loads later, the hint", function()
    local c, frames = tipFixture()
    local requestsBefore = #c.loadRequests
    enter(frames[1])
    equal(tipText(c), table.concat({ "Felcloth Boots", "Cloth, Feet",
        "Binds when equipped: equip it or sell it to a vendor to collect.", " ", "Other items using this appearance:",
        "Felcloth Boots | Collected", "Abjurer's Boots | World Drop", "Retrieving item information | Quest",
        "Click to check the auction house." }, "\n"), "the lines: no cycle arrow and no spacer, nothing cycles")
    local lines = GameTooltip.lines
    equal(lines[6].rg .. "," .. lines[6].rb, "1,0.1", "Collected in green")
    equal(lines[8].r .. "," .. lines[8].g, "1,0.125", "the loading name in red")
    equal(#c.loadRequests - requestsBefore, 1, "item data asked for on hover")
    equal(requested(c, 503), 1, "for the item without a name, of this appearance")
    leave(frames[1])
    enter(frames[1])
    equal(requested(c, 503), 1, "a second hover asks nothing again")
    c.advance(1.1)
    check(tipText(c):find("\nCowl of Dusk | Quest", 1, true), "the name fills in once loaded, got\n" .. tipText(c))
    -- one item: no list, its source under its name
    leave(frames[1])
    enter(frames[2])
    equal(tipText(c), "Patchwork Shoes\nVendor\nCloth, Feet\nBinds when equipped: equip it or sell it to a vendor to collect.\n"
        .. "Click to check the auction house.", "one item")
    sentNothing(c, "hovering")
    noErrors(c, "tooltip")
end)

test("TC-35 tooltip: the kept price for found, Not for sale for not for sale, nothing for no result; none while the flyout is open", function()
    local c, frames = tipFixture()
    c.ah.listings = { listing("Abjurer's Boots", 501, 500) }
    enter(frames[1])
    check(not tipText(c):find("Lowest price", 1, true), "no result: no price line")
    leave(frames[1])
    c.click(frames[1].button)
    c.click(frames[2].button)
    c.advance(10)
    enter(frames[1])
    local text = tipText(c)
    check(text:find(" \nLowest price | 5s\nChecked just now\nClick to see the items for sale.", 1, true), "found, got\n" .. text)
    leave(frames[1])
    enter(frames[2])
    text = tipText(c)
    check(text:find("Lowest price | Not for sale\nChecked just now", 1, true), "not for sale, got\n" .. text)
    c.click(frames[2].button)
    check(visible(itemListFrame(c)), "the flyout opens")
    check(not GameTooltip:IsShown(), "no tooltip while the tile's flyout is open")
    noErrors(c, "kept price")
end)

test("TC-35 tooltip: a single boss drop says its boss and instance, as Collections does", function()
    local c, tabs = visitTwice({ appearances = { { id = 2, uiOrder = 1, sources = { 21 }, sourceTypes = { 1 }, classes = { [9] = true } } },
        sourceItems = { [21] = 601 }, drops = { [21] = { { encounter = "Ragnaros", instance = "Molten Core", difficulties = {} } } } })
    tabs[1].scripts.OnClick(tabs[1])
    enter(tileFrames(c)[1])
    equal(c.tooltipTexts()[2], "Drop: Ragnaros (Molten Core)", "the encounter and instance")
    noErrors(c, "boss drop")
end)

test("TC-36 art: with the templates and atlases each element is built from them", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local inset = find(c, function(w) return w.template == "CollectionsBackgroundTemplate" end)
    check(inset, "the Collections inset")
    equal(point(inset) .. " " .. inset.points[2].point .. " " .. inset.points[2].x .. "," .. inset.points[2].y,
        "0,-66 BOTTOMRIGHT 0,0", "from y 66 to the panel's bottom")
    for _, key in ipairs({ "BGCornerTopLeft", "BGCornerTopRight", "BGCornerBottomLeft", "BGCornerBottomRight" }) do
        check(not inset[key].shown, key .. " hidden")
    end
    local f = tileFrames(c)[1]
    check(f.edge and f.openGlow and f.hoverGlow, "the tile's atlases")
    -- ledger (slice B): the scan control's one label
    local scan = find(c, function(w) return w.kind == "Button" and w.text == "Scan slot" end)
    equal(scan.glyph and scan.glyph.calls.SetAtlas[1], "UI-RefreshButton", "the scan glyph")
    equal(scan.width .. "x" .. scan.height .. " " .. point(scan), "110x20 28,-443", "the scan button keeps its size and place")
    equal(scan.glyph.width, 14, "the glyph 14 square")
    equal(point(scan:GetFontString()), "8,0", "the text moved right by half the glyph")
    local fly = openTile(c, f)
    local stripes = findAll(c, function(w) return w.kind == "Texture" and under(w, fly) and w.calls.SetAtlas
        and w.calls.SetAtlas[1] == "auctionhouse-rowstripe-1" end)
    equal(#stripes, 2, "the row stripe on alternate rows")
    local arrows = arrowsOf(c)
    equal(arrows[1].calls.SetHighlightTexture[1], "Interface\\Buttons\\UI-Common-MouseHilight", "the arrows' highlight")
    local empty = find(c, function(w) return w.kind == "FontString" and w.template == "GameFontNormalMed3" end)
    check(empty, "the empty heading in GameFontNormalMed3")
    noErrors(c, "art")
end)

test("TC-36 art: each template and atlas refused in turn: the fallback, nothing raises", function()
    local cases = {
        { noTemplates = { CollectionsBackgroundTemplate = true }, see = function(c)
            check(not find(c, function(w) return w.template == "CollectionsBackgroundTemplate" end), "no inset") end },
        { noAtlases = { ["transmog-wardrobe-border-uncollected"] = true }, see = function(c, f)
            check(f.edge == nil, "no border atlas")
            equal(table.concat(f.border.color, ","), "0.302,0.267,0.216,1", "the board's line colour") end },
        { noAtlases = { ["transmog-wardrobe-border-selected"] = true }, see = function(c, f)
            check(f.openGlow == nil, "no open atlas")
            c.click(f.button) c.advance(10) c.click(f.button)
            equal(f.border.color[2], 0.82, "open: the gold line") end },
        { noAtlases = { ["transmog-wardrobe-border-highlighted"] = true }, see = function(c, f)
            check(f.hoverGlow == nil, "no hover atlas")
            enter(f)
            equal(f.border.color[1], 0.965, "hover: the light line")
            leave(f)
            equal(f.border.color[1], 0, "the line goes back") end },
        { noAtlases = { ["auctionhouse-rowstripe-1"] = true, ["auctionhouse-ui-row-highlight"] = true }, see = function(c, f)
            local fly = openTile(c, f)
            check(not find(c, function(w) return under(w, fly) and w.calls.SetAtlas
                and w.calls.SetAtlas[1]:find("^auctionhouse.*row") end), "no row atlas")
            local row = rowBuy(c):GetParent()
            row.scripts.OnEnter(row)
            check(visible(row.highlight) and row.highlight.color, "the row highlight in colour") end },
        -- ledger (slice B): the scan control's one label; the toggles' Media
        -- fallback case is removed with the toggles
        { noAtlases = { ["UI-RefreshButton"] = true }, see = function(c)
            local scan = find(c, function(w) return w.kind == "Button" and w.text == "Scan slot" end)
            check(scan.glyph == nil, "text only")
            equal(scan.width .. " " .. point(scan), "110 28,-443", "same size and place") end },
        { noAtlases = true, noTemplates = { CollectionsBackgroundTemplate = true }, noSetLight = true, see = function() end },
    }
    for i, case in ipairs(cases) do
        local id = 1006 * 10 + 1
        local opts = { noAtlases = case.noAtlases, noTemplates = case.noTemplates, fileIDs = case.fileIDs, noSetLight = case.noSetLight }
        local c, tabs = visitTwice(opts)
        c.ah.listings = { listing("Item " .. id, id, 500) }
        tabs[1].scripts.OnClick(tabs[1])
        local f = tileFrames(c)[1]
        case.see(c, f)
        enter(f)
        leave(f)
        TC.BrowserState.NextPage()
        noErrors(c, "case " .. i)
    end
end)

test("TC-36 light: Collections' light on tile models when SetLight exists; skipped without it", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    equal(#c.lights, 24, "one light per tile model")
    local l = c.lights[1]
    equal(tostring(l.enabled) .. " " .. l.light.point.x .. "," .. l.light.point.y .. "," .. l.light.point.z .. " "
        .. l.light.ambientIntensity .. " " .. l.light.diffuseIntensity .. " " .. tostring(l.light.omnidirectional),
        "true -1,1,-1 1.05 0 false", "ItemModelBaseMixin:OnLoad's values")
    openTile(c, tileFrames(c)[1])
    equal(#c.lights, 24, "the flyout has no model")
    for _, opts in ipairs({ { noSetLight = true }, { noLightMakers = true } }) do
        local d, t = visitTwice(opts)
        t[1].scripts.OnClick(t[1])
        openTile(d, tileFrames(d)[1])
        equal(#d.lights, 0, "no light")
        noErrors(d, "without the light")
    end
end)

test("TC-36 whole: nothing before the tab; opening it, hovering every tile of a page and turning pages sends nothing", function()
    local c, tabs = visitTwice()
    equal(#tileFrames(c), 0, "no tile before the tab is selected")
    check(not find(c, function(w) return w.template == "CollectionsBackgroundTemplate" end), "no inset before the tab")
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    for _ = 1, 3 do
        for _, f in ipairs(frames) do enter(f) leave(f) end
        enter(frames[5])
        TC.BrowserState.NextPage()
        check(not GameTooltip:IsShown(), "the page turn hid the tooltip")
    end
    c.advance(30)
    sentNothing(c, "hover and paging")
    equal(#c.ah.more, 0, "page requests")
    noErrors(c, "whole")
end)

-- ledger (slice B): the toggles' glyph, ring, dimming and Media fallback
-- assertions are removed with the toggles; the mark's place stays. "round
-- toggles: plain round plates ..." is removed: the toggles no longer exist;
-- the slot row keeps its own round art ("whole: the slot row's 14 buttons").
test("chosen art: the mark at the funnel's top right", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    check(not find(c, function(w) return w.template == "SquareIconButtonTemplate" end), "no square template frame")
    local mark = markOf(c)
    equal(mark.points[1].point .. " " .. mark.points[1].relativePoint .. " " .. point(mark), "CENTER TOPRIGHT 2,-9",
        "the mark on the top right corner (slice C)")
    -- slice C: at least 22, on the funnel's corner, inside the panel (800
    -- wide window, Blizzard_AuctionHouseFrame.xml:5, less 5 and 4) with 4
    -- to spare, its top below the panel's
    local funnel = funnelOf(c)
    local cx, cy = funnel.points[1].x + funnel.width + mark.points[1].x, funnel.points[1].y + mark.points[1].y
    local left, right, top, bottom = cx - mark.width / 2, cx + mark.width / 2, cy + mark.height / 2, cy - mark.height / 2
    check(mark.width >= 22 and mark.height >= 22, "a mark of at least 22")
    equal(table.concat({ left, right, top, bottom }, ","), "764,786,-2,-24", "the mark's box in the panel")
    check(right <= 800 - 5 - 4 - 4 and top <= -2, "inside the panel, clear of the border")
    check(left > funnel.points[1].x + funnel.width / 2 and bottom > funnel.points[1].y - funnel.height,
        "it covers the funnel's right part only, above its bottom")
    noErrors(c, "chosen art")
end)

-- ledger (slice D2): the funnel's Media file comes first now; these art
-- tests run with that file failing, so they cover the fallbacks
local NO_FUNNEL_FILE = { ["Interface\\AddOns\\TransmogChecker\\Media\\funnel"] = true }
test("chosen art: the funnel's settings art with its hover and pressed forms; then Map-Filter-Button; then the text", function()
    local c, tabs = visitTwice({ appearances = manySlots(), missingFiles = NO_FUNNEL_FILE })
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    equal(funnel.icon.calls.SetAtlas[1], "common-dropdown-a-button-settings-shadowless", "the owner's art")
    equal(funnel.width .. "x" .. funnel.height .. " " .. point(funnel), "30x30 743,-4", "its box and place")
    funnel.scripts.OnEnter(funnel)
    equal(funnel.icon.calls.SetAtlas[1], "common-dropdown-a-button-settings-hover-shadowless", "hover")
    funnel.scripts.OnLeave(funnel)
    equal(funnel.icon.calls.SetAtlas[1], "common-dropdown-a-button-settings-shadowless", "back")
    local d, t = visitTwice({ appearances = manySlots(), noAtlases = { ["common-dropdown-a-button-settings-shadowless"] = true },
        missingFiles = NO_FUNNEL_FILE })
    t[1].scripts.OnClick(t[1])
    equal(funnelOf(d).icon.calls.SetAtlas[1], "Map-Filter-Button", "the first fallback")
    local e, u = visitTwice({ appearances = manySlots(), noAtlases = { ["common-dropdown-a-button-settings-shadowless"] = true,
        ["Map-Filter-Button"] = true }, missingFiles = NO_FUNNEL_FILE })
    u[1].scripts.OnClick(u[1])
    equal(funnelOf(e).text, "Filter", "the text last")
    for _, x in ipairs({ c, d, e }) do noErrors(x, "funnel art") end
end)

---------------------------------------------------------------- Fixes after QA (TC-36, TC-35)

-- A texture, font string or mask: a region, not a frame.
local function isRegion(w) return w.kind == "Texture" or w.kind == "FontString" or w.kind == "MaskTexture" end

test("F1 inset: every text and texture of ours lies on a frame above the inset; the content frame takes no mouse", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local inset = find(c, function(w) return w.template == "CollectionsBackgroundTemplate" end)
    local panel = inset.parent
    equal(inset:GetFrameLevel(), panel:GetFrameLevel(), "the inset is at the panel's own level (useParentLevel)")
    local content = find(c, function(w) return w.kind == "Frame" and w.parent == panel and w.calls.SetAllPoints
        and w.calls.SetAllPoints[1] == panel end)
    check(content, "a content frame covering the panel")
    local at = {}
    for i, child in ipairs(panel.children) do at[child] = i end
    check(at[content] > at[inset], "the content frame is created after the inset")
    check(content:GetFrameLevel() > inset:GetFrameLevel(), "the content frame is above the inset")
    check(not (content.calls.EnableMouse and content.calls.EnableMouse[1]), "the content frame takes no mouse")
    check(next(content.scripts) == nil, "and has no scripts")
    local onContent = findAll(c, function(w) return isRegion(w) and w.parent == content end)
    equal(#onContent, 7, "count, status, progress back, fill and the three border pieces are on it")
    local function walk()
        local regions, frames = 0, 0
        for _, w in ipairs(c.widgets) do
            if w ~= inset and w ~= panel and under(w, panel) and not under(w, inset) then
                if isRegion(w) then
                    regions = regions + 1
                    check(w.parent ~= panel, "a region of the panel itself: " .. w.kind .. " " .. tostring(w.text))
                    check(w.parent:GetFrameLevel() > inset:GetFrameLevel(), "a region on a frame not above the inset")
                elseif w.kind == "Frame" or w.kind == "Button" or w.kind == "DropdownButton" or w.kind == "DressUpModel"
                    or w.kind == "EditBox" then
                    frames = frames + 1
                    check(w:GetFrameLevel() > inset:GetFrameLevel(), "a frame not above the inset: " .. w.kind .. " " .. tostring(w.text))
                end
            end
        end
        check(regions > 100 and frames > 50, "the walk saw the browser: " .. regions .. " regions, " .. frames .. " frames")
    end
    walk()
    openTile(c, tileFrames(c)[1])
    walk()
    noErrors(c, "inset levels")
end)

test("F2 tooltip: the boss-drop strings have English fallbacks; the line is produced with each global nil", function()
    local names = { "WARDROBE_TOOLTIP_ENCOUNTER_SOURCE", "WARDROBE_TOOLTIP_BOSS_DROP_FORMAT",
        "WARDROBE_TOOLTIP_BOSS_DROP_FORMAT_WITH_DIFFICULTIES" }
    for _, difficulties in ipairs({ {}, { "Normal", "Heroic" } }) do
        local want = difficulties[1] and "Drop: Ragnaros (Molten Core) (Normal, Heroic)" or "Drop: Ragnaros (Molten Core)"
        for _, missing in ipairs({ names[1], names[2], names[3], "all" }) do
            local c, tabs = visitTwice({ appearances = { { id = 2, uiOrder = 1, sources = { 21 }, sourceTypes = { 1 }, classes = { [9] = true } } },
                sourceItems = { [21] = 601 }, drops = { [21] = { { encounter = "Ragnaros", instance = "Molten Core", difficulties = difficulties } } } })
            tabs[1].scripts.OnClick(tabs[1])
            for _, name in ipairs(names) do
                if missing == "all" or missing == name then _G[name] = nil end
            end
            enter(tileFrames(c)[1])
            equal(c.tooltipTexts()[2], want, "boss line with " .. missing .. " nil")
            noErrors(c, "drop fallbacks")
        end
    end
end)

-- the tooltip's lines as text, from the state
local function stateTip(appearance)
    local out = {}
    for i, l in ipairs(TC.BrowserState.TileTooltip(appearance)) do out[i] = l.right and (l.text .. " | " .. l.right) or l.text end
    return table.concat(out, "\n")
end

test("F3 tooltip: the last lines follow the tile's state", function()
    local c = checkState({ [1] = { 500 } })
    local tiles = TC.BrowserState.View().tiles
    local a1, a2, a3 = tiles[1].appearance, tiles[2].appearance, tiles[3].appearance
    check(stateTip(a1):find("Click to check the auction house.$"), "no result: check hint, got\n" .. stateTip(a1))
    click(tiles[1])
    local reading = stateTip(a1)
    check(not reading:find("Click", 1, true) and not reading:find("Lowest price", 1, true), "reading: no hint, got\n" .. reading)
    c.advance(10)
    check(stateTip(a1):find("Lowest price | 5s\nChecked just now\nClick to see the items for sale.$"), "price, got\n" .. stateTip(a1))
    click(tiles[2])
    c.advance(10)
    local none = stateTip(a2)
    check(none:find("Lowest price | Not for sale\nChecked just now\nClick for details.$"), "not for sale, got\n" .. none)
    check(not none:find("items for sale", 1, true), "no items hint under Not for sale")
    c.ah.fail = true
    click(tiles[3])
    c.advance(10)
    local failed = stateTip(a3)
    check(failed:find("No answer from the auction house.\nClick to check again.$"), "no answer, got\n" .. failed)
    check(not failed:find("Click to check the auction house.", 1, true), "no answer: not the first-time hint")
    c.ah.fail = false
    click(tiles[3])
    local again = stateTip(a3)
    check(not again:find("Click", 1, true) and not again:find("No answer", 1, true), "checking again: no hint, got\n" .. again)
end)

-- 2026-12-02 in-game report: the Native Pants tile was headed "Lace Pants", a quest
-- source of the look, though only Native Pants is for sale. A look for sale heads
-- its tooltip with the cheapest item for sale.
do
-- more: the look's sources, sourceTypes, categoryOmits and collectedSource,
-- and items added to the two pants
local function lacePantsState(listings, more)
    more = more or {}
    local items = {
        [650002] = { name = "Native Pants", quality = 3, bindType = 2, subType = "Cloth", equipLoc = "INVTYPE_LEGS", classID = 4, subClassID = 1 },
        [650009] = { name = "Lace Pants", quality = 3, bindType = 1, subType = "Cloth", equipLoc = "INVTYPE_LEGS", classID = 4, subClassID = 1 },
    }
    for itemID, item in pairs(more.items or {}) do items[itemID] = item end
    local c = bootState({ realSortSources = true,
        appearances = { { id = 65000, uiOrder = 5, category = 10, classes = { [9] = true },
            sources = more.sources or { 650002, 650009 }, sourceTypes = more.sourceTypes or { 4, 2 },
            categoryOmits = more.categoryOmits, collectedSource = more.collectedSource } },
        items = items,
        saved = { show = "all", scanWhenShown = false, sort = "priceLow", slot = "legs", class = "own", armorType = "all", forSaleOnly = false } })
    c.qualityColors = { [3] = { 0, 0.44, 0.87 } }
    -- Blizzard's default-source pick (CollectionsUtil.lua:3-39, forever branch): the uncollected quest source wins
    Constants = Constants or { Transmog = { NoTransmogID = 0 } }
    CollectionWardrobeUtil.GetDefaultSourceIndex = function(sources, primarySourceID)
        local collectedSourceIndex, unusableSourceIndex, uncollectedSourceIndex
        for i, sourceInfo in ipairs(sources) do
            if sourceInfo.isCollected then
                if sourceInfo.useError then
                    if not unusableSourceIndex or primarySourceID == sourceInfo.sourceID then unusableSourceIndex = i end
                elseif primarySourceID == sourceInfo.sourceID then collectedSourceIndex = i; break
                elseif not collectedSourceIndex then
                    collectedSourceIndex = i
                    if primarySourceID == Constants.Transmog.NoTransmogID then break end
                end
            elseif not uncollectedSourceIndex or primarySourceID == sourceInfo.sourceID then
                uncollectedSourceIndex = i
            end
        end
        return collectedSourceIndex or unusableSourceIndex or uncollectedSourceIndex or 1
    end
    c.ah.listings = listings
    TC.BrowserState.Refresh()
    TC.BrowserState.ScanAgain()
    c.advance(30)
    return c
end
local function lacePantsTip()
    local lines = TC.BrowserState.TileTooltip(TC.BrowserState.View().tiles[1].appearance)
    return lines, stateTip(TC.BrowserState.View().tiles[1].appearance)
end

test("F3 tooltip: a look for sale heads with the cheapest item for sale", function()
    lacePantsState({ listing("Native Pants", 650002, 235), listing("Native Pants", 650002, 900) })
    local lines, text = lacePantsTip()
    equal(lines[1].text, "Native Pants", "head; tooltip:\n" .. text)
    check(text:find("Lowest price", 1, true), "a lowest price line, got\n" .. text)
end)

test("F3 tooltip: the head takes the cheapest item's quality colour and bind line", function()
    lacePantsState({ listing("Native Pants", 650002, 235) })
    local lines, text = lacePantsTip()
    equal(lines[1].text, "Native Pants", "head; tooltip:\n" .. text)
    equal(lines[1].color[3], 0.87, "quality colour (blue)")
    check(text:find("Binds when equipped", 1, true), "the cheapest item's bind line, got\n" .. text)
end)

test("F3 tooltip: the head names the cheapest variant once its name is known", function()
    local c = lacePantsState({ listing("Native Pants", 650002, 235, { itemSuffix = 7 }), listing("Native Pants", 650002, 900, { itemSuffix = 9 }) })
    c.ah.keyNames["650002:7"] = "Native Pants of the Whale"
    -- opening the item list asks for the variants' names
    TC.BrowserState.ClickTile(TC.BrowserState.View().tiles[1].appearance)
    TC.BrowserState.View()
    c.advance(1)
    TC.BrowserState.KeyInfoReceived(650002)
    TC.BrowserState.View()
    local lines, text = lacePantsTip()
    equal(lines[1].text, "Native Pants of the Whale", "head; tooltip:\n" .. text)
end)

test("F3 tooltip: a look not for sale keeps Collections' default source as its head", function()
    -- as in game (appearance 65955): the left-out Native Pants source's id is the higher
    lacePantsState({}, { sources = { 650009, 650012 }, sourceTypes = { 2, 4 }, categoryOmits = { [650012] = true },
        items = { [650012] = { name = "Native Pants", quality = 3, bindType = 2, subType = "Cloth", equipLoc = "INVTYPE_LEGS",
            classID = 4, subClassID = 1 } } })
    local lines, text = lacePantsTip()
    equal(lines[1].text, "Lace Pants", "head; tooltip:\n" .. text)
    check(text:find("\nNative Pants | World Drop", 1, true), "Native Pants among the other items, got\n" .. text)
    check(text:find("Not for sale", 1, true), "not for sale line, got\n" .. text)
end)

-- Measured in game on 2026-12-02 (/tcprobe, appearance 65955): GetAppearanceSources
-- gave only the Lace Pants quest source; GetAllAppearanceSources also gave the
-- Native Pants world drop, and for appearance 64956 a source whose item never got
-- a name (item 215379, not on the server).
local OMITS_NATIVE = { categoryOmits = { [650002] = true } }
local function lacePantsShown()
    for _, tile in ipairs(TC.BrowserState.View().tiles) do
        if tile.appearance and tile.appearance.id == 65000 then return true end
    end
    return false
end
-- Native Pants collected, Lace Pants, and a vendor source the category leaves
-- out whose item fails to load
local PHANTOM = { sources = { 650002, 650009, 650099 }, sourceTypes = { 4, 2, 3 }, collectedSource = 650002,
    categoryOmits = { [650099] = true }, items = { [650099] = { load = "fail" } } }

test("F3 tooltip: an item for sale that GetAppearanceSources leaves out heads the tooltip", function()
    local c = lacePantsState({ listing("Native Pants", 650002, 235) }, OMITS_NATIVE)
    local lines, text = lacePantsTip()
    equal(lines[1].text, "Native Pants", "head; tooltip:\n" .. text)
    check(text:find("\nLace Pants | Quest", 1, true), "Lace Pants among the other items, got\n" .. text)
    noErrors(c, "left-out source")
end)

test("Source filter: a source GetAppearanceSources leaves out counts for the look", function()
    local c = lacePantsState({}, OMITS_NATIVE)
    check(lacePantsShown(), "shown with every source ticked")
    TC.BrowserState.SetSource(2, false)
    check(lacePantsShown(), "Quest off: its World Drop source keeps it")
    TC.BrowserState.SetSource(4, false)
    equal(lacePantsShown(), false, "Quest and World Drop off: gone")
    noErrors(c, "Source filter")
end)

test("F3 tooltip: a left-out source whose item fails to load gives no line and no error; the look still shows", function()
    local c = lacePantsState({}, PHANTOM)
    stateTip(TC.BrowserState.View().tiles[1].appearance)
    c.advance(1)
    check(lacePantsShown(), "the look still shows")
    local lines, text = lacePantsTip()
    equal(lines[1].text, "Native Pants", "the collected source heads; tooltip:\n" .. text)
    check(not text:find("Retrieving", 1, true), "no retrieving line, got\n" .. text)
    for i, line in ipairs(lines) do check(type(line.text) == "string" and line.text ~= "", "line " .. i .. " blank") end
    check(text:find("\nLace Pants | Quest", 1, true), "Lace Pants listed, got\n" .. text)
    noErrors(c, "browser tooltip")
    -- the item tooltip's other items, on a fresh client
    c = lacePantsState({}, PHANTOM)
    c.fire("ADDON_LOADED", "TransmogChecker")
    check(TC.SetSetting("otherItems", "always"), "the setting is taken")
    local link = "|cff0070dd|Hitem:650009::::::::60:9::::::|h[Lace Pants]|h|r"
    c.hoverItem(link)
    c.advance(1)
    local after = table.concat(c.hoverItem(link), "\n")
    check(not after:find("Retrieving", 1, true), "no retrieving line once the item failed, got\n" .. after)
    check(after:find("Native Pants", 1, true), "Native Pants listed, got\n" .. after)
    noErrors(c, "item tooltip")
end)

test("F3 tooltip: a raise for a left-out source's info leaves out that source only", function()
    local c = lacePantsState({ listing("Native Pants", 650002, 235) }, OMITS_NATIVE)
    local appearance = TC.BrowserState.View().tiles[1].appearance
    local info = C_TransmogCollection.GetSourceInfo
    C_TransmogCollection.GetSourceInfo = function(s) if s == 650002 then error("boom") end return info(s) end
    local ok, lines = pcall(TC.BrowserState.TileTooltip, appearance)
    C_TransmogCollection.GetSourceInfo = info
    check(ok, "no error: " .. tostring(lines))
    equal(lines[1].text, "Lace Pants", "the category's source heads")
    noErrors(c, "raise")
end)

-- A source only GetAllAppearanceSources gives is listed once its item has a name,
-- after the category's sources, and not when its item is already listed.
local NATIVE_LATE = { name = "Native Pants", quality = 3, bindType = 2, subType = "Cloth", equipLoc = "INVTYPE_LEGS",
    classID = 4, subClassID = 1, load = 1 }
local function lateNative()
    return { sources = { 650009, 650012 }, sourceTypes = { 2, 4 }, categoryOmits = { [650012] = true },
        items = { [650012] = NATIVE_LATE } }
end
local LACE_LINK = "|cff0070dd|Hitem:650009::::::::60:9::::::|h[Lace Pants]|h|r"

test("F3 tooltip: a left-out source whose item fails to load shows no Retrieving line at the first hover", function()
    local c = lacePantsState({}, PHANTOM)
    local first = stateTip(TC.BrowserState.View().tiles[1].appearance)
    check(not first:find("Retrieving", 1, true), "no retrieving line, got\n" .. first)
    noErrors(c, "first hover")
end)

test("F3 tooltip: a left-out source whose item never answers is never listed", function()
    local c = lacePantsState({}, { sources = { 650002, 650009, 650099 }, sourceTypes = { 4, 2, 3 }, collectedSource = 650002,
        categoryOmits = { [650099] = true }, items = { [650099] = { load = "never" } } })
    stateTip(TC.BrowserState.View().tiles[1].appearance)
    c.advance(30)
    local later = stateTip(TC.BrowserState.View().tiles[1].appearance)
    check(not later:find("Retrieving", 1, true), "no retrieving line after 30 s, got\n" .. later)
    check(later:find("\nLace Pants | Quest", 1, true), "Lace Pants listed, got\n" .. later)
    noErrors(c, "never answers")
end)

test("item tooltip: a left-out source without a name is not listed, and joins once named", function()
    local c = lacePantsState({}, PHANTOM)
    c.fire("ADDON_LOADED", "TransmogChecker")
    check(TC.SetSetting("otherItems", "always"), "the setting is taken")
    local first = table.concat(c.hoverItem(LACE_LINK), "\n")
    check(not first:find("Retrieving", 1, true), "no retrieving line at the first hover, got\n" .. first)
    c = lacePantsState({}, lateNative())
    c.fire("ADDON_LOADED", "TransmogChecker")
    check(TC.SetSetting("otherItems", "always"), "the setting is taken")
    first = table.concat(c.hoverItem(LACE_LINK), "\n")
    check(not first:find("Retrieving", 1, true) and not first:find("Native Pants", 1, true), "nothing listed yet, got\n" .. first)
    c.advance(2)
    local after = table.concat(c.hoverItem(LACE_LINK), "\n")
    check(after:find("Native Pants", 1, true), "Native Pants listed once named, got\n" .. after)
    noErrors(c, "item tooltip")
end)

test("Source filter: a left-out source without a name counts for nothing, also after its item failed", function()
    local c = lacePantsState({}, PHANTOM)
    TC.BrowserState.SetSource(2, false)
    TC.BrowserState.SetSource(4, false)
    equal(lacePantsShown(), false, "Vendor only, before the item failed")
    -- the item fails (a tooltip asks for its name)
    TC.BrowserState.SetSource(2, true)
    stateTip(TC.BrowserState.View().tiles[1].appearance)
    c.advance(1)
    TC.BrowserState.SetSource(2, false)
    equal(lacePantsShown(), false, "Vendor only, after the item failed")
    noErrors(c, "Source filter")
end)

test("Source filter: a left-out source counts once its item's name arrives", function()
    local c = lacePantsState({}, lateNative())
    TC.BrowserState.SetSource(2, false)
    equal(lacePantsShown(), false, "Quest off, Native Pants not named yet")
    -- the tooltip asks for the name; the listener redraws
    TC.BrowserState.SetSource(2, true)
    stateTip(TC.BrowserState.View().tiles[1].appearance)
    c.advance(2)
    TC.BrowserState.SetSource(2, false)
    check(lacePantsShown(), "Quest off: Native Pants' World Drop keeps it once named")
    noErrors(c, "Source filter")
end)

test("F3 tooltip: a look not for sale keeps its head when a left-out source's name loads", function()
    local c = lacePantsState({}, lateNative())
    local appearance = TC.BrowserState.View().tiles[1].appearance
    local lines1 = TC.BrowserState.TileTooltip(appearance)
    c.advance(2)
    local lines2, text = lacePantsTip()
    equal(lines1[1].text, "Lace Pants", "head before the load")
    equal(lines2[1].text, "Lace Pants", "head after the load; tooltip:\n" .. text)
    check(text:find("\nNative Pants | World Drop", 1, true), "Native Pants listed once named, got\n" .. text)
end)

test("F3 tooltip: a collected left-out source does not take the head of a look not for sale", function()
    lacePantsState({}, { sources = { 650009, 650012 }, sourceTypes = { 2, 4 }, categoryOmits = { [650012] = true },
        collectedSource = 650012, items = { [650012] = { name = "Native Pants", quality = 3, bindType = 2, subType = "Cloth",
            equipLoc = "INVTYPE_LEGS", classID = 4, subClassID = 1 } } })
    local lines, text = lacePantsTip()
    equal(lines[1].text, "Lace Pants", "Collections' default source heads; tooltip:\n" .. text)
end)

test("F3 tooltip: a look for sale heads with a left-out item once its name arrives", function()
    local c = lacePantsState({ listing("Native Pants", 650012, 235) }, lateNative())
    local lines1 = TC.BrowserState.TileTooltip(TC.BrowserState.View().tiles[1].appearance)
    equal(lines1[1].text, "Lace Pants", "head while Native Pants has no name")
    c.advance(2)
    local lines2, text = lacePantsTip()
    equal(lines2[1].text, "Native Pants", "head once named; tooltip:\n" .. text)
    noErrors(c, "for sale")
end)

test("F3 tooltip: a left-out source of an item already listed is not listed again", function()
    local c = lacePantsState({}, { sources = { 650002, 650009, 650098 }, sourceTypes = { 4, 2, 4 },
        categoryOmits = { [650098] = true } })
    local info = C_TransmogCollection.GetSourceInfo
    C_TransmogCollection.GetSourceInfo = function(s)
        local r = info(s)
        if s == 650098 and type(r) == "table" then
            r.itemID = 650002; r.name = "Native Pants"; r.quality = 3
        end
        return r
    end
    local ok, text = pcall(stateTip, TC.BrowserState.View().tiles[1].appearance)
    C_TransmogCollection.GetSourceInfo = info
    check(ok, "no error: " .. tostring(text))
    local n = 0
    for _ in text:gmatch("Native Pants") do n = n + 1 end
    equal(n, 1, "Native Pants rows (Lace Pants heads); tooltip:\n" .. text)
    noErrors(c, "duplicate item")
end)
end

test("F3 tooltip: a partial scan result has a price and no age", function()
    local c = scanState({ [1010] = 500, [1020] = 300, [1030] = 700 })
    c.ah.pageSize = 2
    sweep()
    c.advance(0.26)
    local first = TC.BrowserState.View().tiles[1]
    local text = stateTip(first.appearance)
    check(text:find("Lowest price | 3s\nClick to see the items for sale.$"), "partial: price, no age, got\n" .. text)
    check(not text:find("Checked", 1, true) and not text:find("Scanned", 1, true), "no age line")
    c.advance(10)
    check(stateTip(TC.BrowserState.View().tiles[1].appearance):find("Lowest price | 3s\nScanned just now\nClick to see the items for sale.$"),
        "the finished scan has its age")
end)

test("F4 tooltip: it hides only while it is ours", function()
    local c, tabs = visitTwice()
    tabs[1].scripts.OnClick(tabs[1])
    local f = tileFrames(c)[3]
    local other = c.newWidget("Frame", nil, UIParent)
    local function foreign()
        enter(f)
        GameTooltip:SetOwner(other, "ANCHOR_TOP")
        GameTooltip:AddLine("someone else's")
        GameTooltip:Show()
    end
    foreign()
    TC.BrowserState.NextPage()
    check(GameTooltip:IsShown() and GameTooltip.owner == other, "a page turn leaves another frame's tooltip")
    TC.BrowserState.PreviousPage()
    foreign()
    tabs[1].frameRef:Hide()
    check(GameTooltip:IsShown() and GameTooltip.owner == other, "leaving the tab leaves it too")
    tabs[1].scripts.OnClick(tabs[1])
    enter(f)
    check(GameTooltip.owner == f.button, "ours is owned by the tile's button")
    TC.BrowserState.NextPage()
    check(not GameTooltip:IsShown(), "our own tooltip still hides on a page turn")
    -- without GetOwner it hides as before
    noErrors(c, "foreign tooltip")
    local d, u = visitTwice({ noGetOwner = true })
    u[1].scripts.OnClick(u[1])
    local g = tileFrames(d)[3]
    enter(g)
    check(GameTooltip.GetOwner == nil, "the fake has no GetOwner")
    GameTooltip:SetOwner(other, "ANCHOR_TOP")
    TC.BrowserState.NextPage()
    check(not GameTooltip:IsShown(), "without GetOwner: hidden as today")
    noErrors(d, "without GetOwner")
end)

-- ledger (slice B): "F5 round toggles keep both centres of the 30 square
-- toggles" is removed: the toggles no longer exist (no toggle: "B whole: the
-- header row").

test("F6 funnel: the open form while its menu is open, the normal form after; pressed forms follow the mouse", function()
    local ART = "common-dropdown-a-button-settings-"
    local c, tabs = visitTwice({ appearances = manySlots(), missingFiles = NO_FUNNEL_FILE })
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    local function atlas() return funnel.icon.calls.SetAtlas[1] end
    local function script(name) funnel.scripts[name](funnel) end
    equal(atlas(), ART .. "shadowless", "normal at the start")
    script("OnEnter")
    equal(atlas(), ART .. "hover-shadowless", "hover")
    script("OnMouseDown")
    check(funnel:IsMenuOpen(), "the press opens the menu")
    equal(atlas(), ART .. "pressedhover-shadowless", "pressed with the pointer over it")
    script("OnMouseUp")
    equal(atlas(), ART .. "hover-shadowless", "released over it: hover")
    script("OnLeave")
    equal(atlas(), ART .. "open-shadowless", "menu open: the open form")
    funnel:CloseMenu()
    equal(atlas(), ART .. "shadowless", "menu closed: the normal form")
    -- pressed, the pointer leaves, released outside: the pressed form goes
    script("OnEnter")
    script("OnMouseDown")
    script("OnLeave")
    equal(atlas(), ART .. "pressed-shadowless", "pressed with the pointer outside")
    script("OnMouseUp")
    equal(atlas(), ART .. "open-shadowless", "released outside: not pressed any more (the menu is open)")
    c.choose("All")
    equal(atlas(), ART .. "shadowless", "a choice closes the menu: normal")
    noErrors(c, "funnel forms")
    -- without the extra atlases: today's behaviour
    local d, t = visitTwice({ appearances = manySlots(), noAtlases = { [ART .. "open-shadowless"] = true,
        [ART .. "pressedhover-shadowless"] = true, [ART .. "pressed-shadowless"] = true }, missingFiles = NO_FUNNEL_FILE })
    t[1].scripts.OnClick(t[1])
    local f = funnelOf(d)
    f.scripts.OnEnter(f)
    equal(f.icon.calls.SetAtlas[1], ART .. "hover-shadowless", "hover while over")
    f.scripts.OnMouseDown(f)
    equal(f.icon.calls.SetAtlas[1], ART .. "shadowless", "without the pressed forms: the normal art while pressed, as before")
    f.scripts.OnMouseUp(f)
    equal(f.icon.calls.SetAtlas[1], ART .. "hover-shadowless", "released over it: hover")
    f.scripts.OnLeave(f)
    equal(f.icon.calls.SetAtlas[1], ART .. "shadowless", "without the open or pressed forms: normal")
    noErrors(d, "funnel without the extra forms")
end)

test("F8 tooltip: it hides when the tab is left, the auction window closes, the slot changes and the toggle changes", function()
    local ways = {
        { "the tab is left", function(c, tabs) tabs[1].frameRef:Hide() end },
        { "the auction window closes", function(c) c.closeAuction() end },
        { "the slot changes", function(c) local b = slotButtons(c)[12] b.scripts.OnClick(b) end },
        -- ledger (slice B): the toggle is gone; a filter that takes the
        -- tile off the grid does the same
        { "a filter takes the tile away", function(c) funnelPick(c, "For sale only") end },
    }
    for _, way in ipairs(ways) do
        local c, tabs = visitTwice({ appearances = manySlots() })
        tabs[1].scripts.OnClick(tabs[1])
        local f = tileFrames(c)[2]
        enter(f)
        check(GameTooltip:IsShown() and GameTooltip.owner == f.button and visible(f.hoverGlow), "hovered before: " .. way[1])
        way[2](c, tabs)
        check(not GameTooltip:IsShown(), "the tooltip hides when " .. way[1])
        check(not visible(f.hoverGlow), "and the hover ends when " .. way[1])
        noErrors(c, way[1])
    end
end)

---------------------------------------------------------------- Weapon types by class (TC-38)

-- The weapon types /tcprobe weapons measured on 2026-11-25, by class, and
-- their union for All classes; the character's own class, the Warlock, also
-- with what it can learn (testpass F10: the client answered 16,23 for it).
local MEASURED = {
    [1] = { mainhand = "13,14,15,16,17,20,21,22,23,24", offhand = "18,19", ranged = "25,26,27" },
    [2] = { mainhand = "13,14,15,20,21,22,24", offhand = "18,19", ranged = "" },
    [3] = { mainhand = "13,14,16,17,20,21,23,24", offhand = "19", ranged = "25,26,27" },
    [4] = { mainhand = "13,14,15,16,17", offhand = "19", ranged = "25,26,27" },
    [5] = { mainhand = "15,16,23", offhand = "19", ranged = "12" },
    [7] = { mainhand = "13,15,16,17,20,22,23", offhand = "18,19", ranged = "" },
    [8] = { mainhand = "14,16,23", offhand = "19", ranged = "12" },
    [9] = { mainhand = "14,16,23", offhand = "19", ranged = "12" },
    [11] = { mainhand = "15,16,17,22,23,24", offhand = "19", ranged = "" },
    all = { mainhand = "13,14,15,16,17,20,21,22,23,24", offhand = "18,19", ranged = "12,25,26,27" },
}
local CLASS_CHOICES = { 1, 2, 3, 4, 5, 7, 8, 9, 11, "all" }
local WEAPON_SLOTS = { "mainhand", "offhand", "ranged" }

-- Two appearances in every weapon category, ids category * 100 + 1 and + 2;
-- 1601, a dagger, is listed under one-handed swords too.
local function everyWeapon()
    local list = {}
    for category = 12, 27 do
        for i = 1, 2 do
            local id = category * 100 + i
            list[#list + 1] = { id = id, uiOrder = 0, minIlvl = i, sources = { id * 10 + 1 }, category = category, classes = {} }
        end
    end
    list[#list + 1] = { id = 1601, uiOrder = 0, minIlvl = 0, sources = { 16011 }, category = CAT.OneHSword, classes = {} }
    return list
end
-- The ids everyWeapon lists under those categories, ascending.
local function idsOf(categories)
    local set, out = {}, {}
    for category in categories:gmatch("%d+") do
        set[category * 100 + 1], set[category * 100 + 2] = true, true
        if category == "14" then set[1601] = true end
    end
    for id in pairs(set) do out[#out + 1] = id end
    table.sort(out)
    return table.concat(out, ","), #out
end
-- The view's tiles' ids, ascending; each appearance must show once.
local function tilesSorted()
    local out, seen = {}, {}
    for _, tile in ipairs(state().View().tiles) do
        local id = tile.appearance.id
        check(not seen[id], "appearance " .. id .. " shown once")
        seen[id] = true
        out[#out + 1] = id
    end
    table.sort(out)
    return table.concat(out, ",")
end
-- The weapon type dropdown's categories, nil without a dropdown.
local function offered()
    local w = state().View().weaponTypes
    if not w then return nil end
    local out = {}
    for i = 2, #w.entries do out[#out + 1] = w.entries[i].value end
    return table.concat(out, ",")
end
local function entriesText(query)
    local out = {}
    for i, e in ipairs(query.itemClassFilters) do out[i] = e.classID .. "." .. e.subClassID .. "." .. (e.inventoryType or "-") end
    return table.concat(out, ",")
end
-- Every class and All classes on the three weapon slots against MEASURED.
local function measuredOnEverySlot(c)
    state().SetFilter("all")
    for _, class in ipairs(CLASS_CHOICES) do
        state().SelectClass(class)
        for _, slot in ipairs(WEAPON_SLOTS) do
            state().SelectSlot(slot)
            c.advance(1)
            local want, who = MEASURED[class][slot], slot .. " for " .. class
            local v = state().View()
            if want == "" then
                equal(v.weaponTypes, nil, who .. ": no weapon type dropdown")
            else
                equal(offered(), want, who .. ": weapon types")
                equal(v.weaponTypes.entries[1].name, "All weapon types", who .. ": first entry")
            end
            local ids, n = idsOf(want)
            equal(tilesSorted(), ids, who .. ": tiles")
            equal(v.count, n .. " appearances", who .. ": count")
        end
    end
end

test("TC-38: each class and All classes offer the measured weapon types on each weapon slot; the list is their union, each once", function()
    local c = slotState({ appearances = everyWeapon() })
    measuredOnEverySlot(c)
    equal(c.setClassCalls, 10, "one pass: nine classes and the restore")
    equal(c.collections.classFilter, 9, "the class filter after")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)

test("TC-38: a Warlock under All classes gets ten main hand types and can choose and list One-Handed Swords", function()
    local c = slotState({ appearances = everyWeapon() })
    state().SetFilter("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    equal(offered(), "14,16,23", "the Warlock's own at the start, with the swords it can learn")
    state().SelectClass("all")
    local v = state().View()
    equal(#v.weaponTypes.entries, 11, "All weapon types and ten types")
    local sword
    for _, e in ipairs(v.weaponTypes.entries) do if e.name == "One-Handed Swords" then sword = e.value end end
    equal(sword, CAT.OneHSword, "One-Handed Swords offered")
    state().SelectWeaponType(sword)
    v = state().View()
    equal(v.weaponTypes.text, "One-Handed Swords", "chosen")
    equal(tileIDs(v), "1601,1401,1402", "the swords in Collections' order")
    equal(v.count, "3 appearances", "count")
end)

test("TC-38: Paladin on Ranged shows the slot's empty state for the class and no weapon type dropdown; nothing raises", function()
    for _, mode in ipairs({ "All", "For sale" }) do
        local c = slotState({ appearances = everyWeapon() })
        state().SetFilter("all")
        local ok, err = pcall(function()
            state().SelectClass(2)
            if mode == "For sale" then sweep() end
            state().SelectSlot("ranged")
            c.advance(10)
        end)
        check(ok, "no error: " .. tostring(err))
        local v = state().View()
        equal(v.weaponTypes, nil, mode .. ": no weapon type dropdown")
        equal(#v.tiles, 0, mode .. ": tiles")
        equal(v.empty and v.empty.text, "No Ranged appearances for Paladin.", mode .. ": the empty state")
    end
end)

test("TC-38: a chosen weapon type stays when the new class has it and goes back to All weapon types when not", function()
    local c = slotState({ appearances = everyWeapon() })
    state().SelectClass("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    local function chosen() return state().View().weaponTypes.text end
    state().SelectWeaponType(CAT.OneHSword)
    state().SelectClass(1)
    equal(chosen(), "One-Handed Swords", "kept for a Warrior")
    state().SelectClass(9)
    equal(chosen(), "One-Handed Swords", "kept for the own Warlock, who can learn them")
    state().SelectClass(5)
    equal(chosen(), "All weapon types", "reset for a Priest")
    equal(state().View().count, "6 appearances", "the Priest's maces, daggers and staves")
    state().SelectWeaponType(CAT.Dagger)
    state().SelectClass(8)
    equal(chosen(), "Daggers", "kept for a Mage")
    state().SelectClass(2)
    equal(chosen(), "All weapon types", "reset for a Paladin")
    state().SelectWeaponType(CAT.Polearm)
    state().ResetFilters()
    equal(state().View().classes.text, "Warlock", "Reset filters: the own class")
    equal(chosen(), "All weapon types", "reset by Reset filters for a Warlock")
end)

test("TC-38: a weapon slot's scan sends every class's weapon types whatever class is chosen", function()
    local expected = { mainhand = "2.0.-,2.7.-,2.4.-,2.15.-,2.13.-,2.1.-,2.8.-,2.5.-,2.10.-,2.6.-",
        offhand = "4.6.-,4.0.23", ranged = "2.19.-,2.2.-,2.3.-,2.18.-" }
    local c = slotState({ appearances = everyWeapon() })
    for _, class in ipairs(CLASS_CHOICES) do
        state().SelectClass(class)
        for _, slot in ipairs(WEAPON_SLOTS) do
            state().SelectSlot(slot)
            local sends = #c.ah.sends
            state().ScanAgain()
            c.advance(30)
            equal(#c.ah.sends, sends + 1, slot .. " for " .. class .. ": one browse")
            equal(entriesText(c.ah.sends[#c.ah.sends].query), expected[slot], slot .. " for " .. class .. ": entries")
        end
    end
end)

test("TC-38: after a scan a class change narrows without a new scan; a sword for sale shows under All classes", function()
    local c = slotState({ appearances = everyWeapon() })
    c.ah.listings = { listing("Item 14011", 14011, 300), listing("Item 16021", 16021, 500) }
    state().SelectClass("all")
    state().SelectSlot("mainhand")
    sweep()
    c.advance(10)
    equal(#c.ah.sends, 1, "one scan")
    equal(tileIDs(state().View()), "1401,1602", "a sword and a dagger for sale under All classes")
    state().SelectClass(5)
    equal(tileIDs(state().View()), "1602", "the dagger only for a Priest")
    state().SelectClass(9)
    equal(tileIDs(state().View()), "1401,1602", "both for the own Warlock, who can learn swords")
    state().SelectClass(1)
    equal(tileIDs(state().View()), "1401,1602", "both for a Warrior")
    state().SelectClass("all")
    c.advance(10)
    equal(#c.ah.sends, 1, "no scan for the class changes")
end)

test("TC-38: the class filter is as found after the weapon slots, never written on the tab or an armor slot, learnt once a visit", function()
    for _, start in ipairs({ 9, 8, 1 }) do
        local c = slotState({ appearances = everyWeapon(), classFilter = start })
        local before = c.snapshot()
        state().SelectSlot("legs")
        state().Refresh()
        equal(c.setClassCalls, nil, start .. ": no write on opening or an armor slot")
        state().SelectSlot("mainhand")
        c.advance(1)
        sameState(before, c.snapshot(), start .. ": after the first weapon slot")
        equal(c.setClassCalls, 10, start .. ": nine classes and the restore")
        for _, slot in ipairs({ "offhand", "ranged", "head", "mainhand" }) do state().SelectSlot(slot) end
        for _, class in ipairs({ 1, "all", 9 }) do state().SelectClass(class) end
        state().Refresh()
        c.advance(5)
        equal(c.setClassCalls, 10, start .. ": one pass in the visit")
        sameState(before, c.snapshot(), start .. ": after the visit")
        state().Reset()
        state().Refresh()
        state().SelectSlot("ranged")
        c.advance(1)
        equal(c.setClassCalls, 20, start .. ": a new visit learns again")
        sameState(before, c.snapshot(), start .. ": after the second visit")
    end
end)

test("TC-38: a raise on the fourth class, a refused class or no answer gives the fixed split and leaves the filter as found", function()
    local cases = { { "raise", { setClassRaisesFor = 4 } }, { "refused", { setClassIgnoredFor = 3 } },
        { "no answer", { noCategoryInfo = true } } }
    for _, case in ipairs(cases) do
        local opts = case[2]
        opts.appearances, opts.classFilter = everyWeapon(), 8
        local c = slotState(opts)
        local before = c.snapshot()
        state().SetFilter("all")
        state().SelectSlot("mainhand")
        c.advance(1)
        sameState(before, c.snapshot(), case[1] .. ", a second later")
        -- the fixed split for every class
        equal(offered(), MEASURED.all.mainhand, case[1] .. ": a Warlock's main hand")
        state().SelectClass(2)
        state().SelectSlot("ranged")
        equal(offered(), MEASURED.all.ranged, case[1] .. ": a Paladin's ranged")
        local calls = c.setClassCalls
        state().SelectSlot("offhand")
        equal(c.setClassCalls, calls, case[1] .. ": not learnt again in the visit")
    end
end)

test("TC-38: nothing is read in the frame of a write: with reads lagging one write behind, the pass ends on the measured table", function()
    local c = slotState({ appearances = everyWeapon(), lagByOne = true, classFilter = 8 })
    local before = c.snapshot()
    state().SetFilter("all")
    state().SelectSlot("mainhand")
    equal(state().View().count, "", "no list while the pass runs")
    equal(c.setClassCalls, 1, "the first class set in the frame of the call")
    c.frame()
    equal(c.setClassCalls, 2, "one class on the next frame")
    c.advance(1)
    equal(c.setClassCalls, 10, "nine classes and the restore, one write a frame")
    sameState(before, c.snapshot(), "after the pass")
    equal(c.pendingTimers(), 0, "no timer left")
    measuredOnEverySlot(c)
    equal(c.setClassCalls, 10, "no further pass")
end)

test("TC-38 F2: a second pass started in the middle of a pass leaves the filter as the first call found it", function()
    for _, start in ipairs({ 8, 1 }) do
        local c = slotState({ appearances = everyWeapon(), classFilter = start })
        local before = c.snapshot()
        state().SelectSlot("mainhand")
        for _ = 1, 4 do c.frame() end
        check(c.collections.classFilter ~= start, start .. ": the first pass runs")
        local first, second
        TC.Appearances.LearnWeaponTypes(function(l) second = l end)
        c.advance(1)
        check(type(second) == "table", start .. ": the second pass ends on a table")
        equal(c.collections.classFilter, start, start .. ": the filter as the first call found it")
        sameState(before, c.snapshot(), start .. ": after both")
        equal(c.pendingTimers(), 0, start .. ": no timer left")
        noErrors(c, "F2 " .. start)
    end
end)

test("TC-38 F3: a refused restore is tried once more on the next frame, then recorded", function()
    local c = slotState({ appearances = everyWeapon(), classFilter = 8, setClassIgnoredAt = { 10 } })
    state().SelectSlot("mainhand")
    c.advance(1)
    equal(c.collections.classFilter, 8, "the second try puts the filter back")
    equal(c.setClassCalls, 11, "nine classes, the refused restore and one more try")
    equal(state().lastError, nil, "nothing recorded")
    equal(offered(), MEASURED[9].mainhand, "the pass still ended on the measured table")
    noErrors(c, "one refused restore")
    c = slotState({ appearances = everyWeapon(), classFilter = 8, setClassIgnoredAt = { 10, 11 } })
    state().SelectSlot("mainhand")
    c.advance(5)
    equal(c.setClassCalls, 11, "no third try")
    equal(c.pendingTimers(), 0, "no timer left")
    check(tostring(state().lastError):find("class filter"), "recorded, got " .. tostring(state().lastError))
    noErrors(c, "both restores refused")
end)

test("TC-38 F4: a raise in GetClassFilter or GetAllClassIDs before the pass gives the fixed split and no write", function()
    for _, what in ipairs({ "getClassFilterRaises", "classListRaises" }) do
        local opts = { appearances = everyWeapon(), classFilter = 8, getClassFilterRaises = what == "getClassFilterRaises" or nil }
        local c = slotState(opts)
        local before = c.snapshot()
        state().SetFilter("all")
        local raised = what == "getClassFilterRaises"
        if what == "classListRaises" then
            -- the first call after this one is the pass's; the state's own class list is called again by View
            local real = C_SpecializationInfo.GetAllClassIDs
            C_SpecializationInfo.GetAllClassIDs = function()
                C_SpecializationInfo.GetAllClassIDs, raised = real, true
                error("fake: GetAllClassIDs failed")
            end
        end
        state().SelectSlot("mainhand")
        c.advance(1)
        check(raised, what .. ": the call raised")
        equal(offered(), MEASURED.all.mainhand, what .. ": the fixed split")
        local _, n = idsOf(MEASURED.all.mainhand)
        equal(state().View().count, n .. " appearances", what .. ": the list shows")
        equal(c.setClassCalls, nil, what .. ": no filter write")
        sameState(before, c.snapshot(), what)
        noErrors(c, what)
    end
end)

test("TC-38: leaving the tab, closing the window or opening Collections during a pass over frames puts the filter back at once", function()
    local ways = {
        { "the tab is left", function(c, tabs) tabs[1].frameRef:Hide() end },
        { "the auction window closes", function(c) c.closeAuction() end },
        { "Collections opens", function() CollectionsJournal = { IsShown = function() return true end } end },
    }
    for _, way in ipairs(ways) do
        local c, tabs = visitTwice({ appearances = everyWeapon(), lagByOne = true, classFilter = 8 })
        tabs[1].scripts.OnClick(tabs[1])
        local before = c.snapshot()
        local b = slotButtons(c)[12]
        b.scripts.OnClick(b)
        c.frame()
        c.frame()
        check(c.collections.classFilter ~= 8, way[1] .. ": the pass runs")
        way[2](c, tabs)
        if way[1] == "Collections opens" then c.frame() end
        sameState(before, c.snapshot(), way[1] .. ": at once")
        local calls = c.setClassCalls
        c.advance(1)
        CollectionsJournal = nil
        equal(c.setClassCalls, calls, way[1] .. ": nothing written after")
        sameState(before, c.snapshot(), way[1] .. ": a second later")
        noErrors(c, way[1])
    end
    -- coming back to the tab learns again and ends with the Warlock's types
    local c, tabs = visitTwice({ appearances = everyWeapon(), lagByOne = true, classFilter = 8 })
    tabs[1].scripts.OnClick(tabs[1])
    local b = slotButtons(c)[12]
    b.scripts.OnClick(b)
    c.frame()
    tabs[1].frameRef:Hide()
    selectBuy()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(1)
    equal(c.collections.classFilter, 8, "the filter after coming back")
    equal(offered(), MEASURED[9].mainhand, "the Warlock's main hand after coming back")
    check(textShown(c, "6 appearances"), "the count drawn: swords, daggers and staves")
end)

test("TC-38 whole: opening the tab, the three weapon slots and every class entry send nothing to the auction house", function()
    local c, tabs = visitTwice({ appearances = everyWeapon() })
    tabs[1].scripts.OnClick(tabs[1])
    local entries = { "All classes", "|cffWARRIORWarrior|r", "|cffPALADINPaladin|r", "|cffHUNTERHunter|r",
        "|cffROGUERogue|r", "|cffPRIESTPriest|r", "|cffSHAMANShaman|r", "|cffMAGEMage|r",
        "|cffWARLOCKWarlock (this character)|r", "|cffDRUIDDruid|r" }
    local buttons, dropdown = slotButtons(c), selector(c, 157)
    for i, slot in ipairs(WEAPON_SLOTS) do
        buttons[11 + i].scripts.OnClick(buttons[11 + i])
        c.advance(1)
        for n, entry in ipairs(entries) do
            openMenu(c, funnelOf(c))
            check(c.choose(entry), "the entry " .. entry)
            local class = n == 1 and "all" or CLASS_CHOICES[n - 1]
            equal(visible(dropdown), MEASURED[class][slot] ~= "",
                slot .. ", " .. entry .. ": the weapon type dropdown")
        end
    end
    c.advance(5)
    sentNothing(c, "weapon slots and classes")
    noErrors(c, "weapon slots and classes")
end)

---------------------------------------------------------------- TC-35 second part: a tooltip that says more than Collections

-- One Head appearance with sources 21, 22, ... (types: their source types,
-- default one boss drop), item 601, 602, ... each; the tile under the pointer.
-- Every other opts field goes to the fake. Answers the client and the
-- tooltip's texts.
local function moreTip(opts, types)
    types = types or { 1 }
    local sources, sourceItems = {}, opts.sourceItems or {}
    for i = 1, #types do
        sources[i] = 20 + i
        sourceItems[20 + i] = sourceItems[20 + i] or 600 + i
    end
    opts.appearances = opts.appearances or { { id = 2, uiOrder = 1, sources = sources, sourceTypes = types,
        collectedSource = opts.collectedSource, classes = { [9] = true } } }
    opts.sourceItems = sourceItems
    local c, tabs = visitTwice(opts)
    tabs[1].scripts.OnClick(tabs[1])
    TC.BrowserState.SetFilter("all")
    -- a class that wears every armor type, so no item type hides the tile
    TC.BrowserState.SelectClass(1)
    enter(tileFrames(c)[1])
    return c, c.tooltipTexts()
end
local function drop(encounter, instance, difficulties)
    return { encounter = encounter, instance = instance, instanceType = 1, tiers = { "Classic" }, difficulties = difficulties or {} }
end
-- texts[from .. to] joined by newlines
local function span(texts, from, to)
    return table.concat({ unpack(texts, from, to) }, "\n")
end
-- an item whose data is in, bind on pickup so no bind line is in the way
local function item(fields)
    local d = { name = "Thing", quality = 2, bindType = 0, subType = "Cloth", classID = 4, subClassID = 1 }
    for k, v in pairs(fields or {}) do d[k] = v end
    return d
end

test("TC-35b drops: a single drop with and without difficulties, as Collections words it", function()
    local c, t = moreTip({ drops = { [21] = { drop("Ragnaros", "Molten Core") } } })
    equal(t[2], "Drop: Ragnaros (Molten Core)", "one drop, no difficulties")
    equal(t[3] and t[3]:find("^Boss drop") , nil, "no list header")
    noErrors(c, "one drop")
    c, t = moreTip({ drops = { [21] = { drop("Ragnaros", "Molten Core", { "Normal", "Heroic" }) } } })
    equal(t[2], "Drop: Ragnaros (Molten Core) (Normal, Heroic)", "one drop with difficulties")
    noErrors(c, "one drop with difficulties")
end)

test("TC-35b drops: several drops, one line each in the client's order, at most 6 and then and N more", function()
    local function drops(n)
        local list = {}
        for i = 1, n do list[i] = drop("Boss " .. i, "Keep " .. i, i == 2 and { "Heroic" } or nil) end
        return list
    end
    local c, t = moreTip({ drops = { [21] = drops(2) }, items = { [601] = item() } })
    equal(span(t, 2, 5), "Boss drop:\nBoss 1 (Keep 1)\nBoss 2 (Keep 2) (Heroic)\nCloth, Feet", "two drops")
    noErrors(c, "two drops")
    c, t = moreTip({ drops = { [21] = drops(6) }, items = { [601] = item() } })
    equal(span(t, 2, 9), "Boss drop:\nBoss 1 (Keep 1)\nBoss 2 (Keep 2) (Heroic)\nBoss 3 (Keep 3)\nBoss 4 (Keep 4)\n"
        .. "Boss 5 (Keep 5)\nBoss 6 (Keep 6)\nCloth, Feet", "six drops: no more line")
    c, t = moreTip({ drops = { [21] = drops(9) }, items = { [601] = item() } })
    equal(span(t, 2, 10), "Boss drop:\nBoss 1 (Keep 1)\nBoss 2 (Keep 2) (Heroic)\nBoss 3 (Keep 3)\nBoss 4 (Keep 4)\n"
        .. "Boss 5 (Keep 5)\nBoss 6 (Keep 6)\nand 3 more\nCloth, Feet", "nine drops")
    noErrors(c, "nine drops")
end)

test("TC-35b drops: a boss source with no drop data, or an empty list, shows the source type", function()
    for _, drops in ipairs({ {}, { [21] = {} } }) do
        local c, t = moreTip({ drops = drops, items = { [601] = item() } })
        equal(span(t, 1, 3), "Thing\nBoss Drop\nCloth, Feet", "no drop data")
        noErrors(c, "no drop data")
    end
end)

test("TC-35b profession: named only where the item's type settles it, plain Profession otherwise", function()
    local cases = {
        { "cloth robe", item({ classID = 4, subClassID = 1, equipLoc = "INVTYPE_CHEST" }), "Profession: Tailoring" },
        { "leather", item({ classID = 4, subClassID = 2, subType = "Leather", equipLoc = "INVTYPE_WAIST" }), "Profession: Leatherworking" },
        { "plate", item({ classID = 4, subClassID = 4, subType = "Plate" }), "Profession: Blacksmithing" },
        { "wand", item({ classID = 2, subClassID = 19, subType = "Wands", equipLoc = "INVTYPE_RANGEDRIGHT" }), "Profession: Enchanting" },
        { "gun", item({ classID = 2, subClassID = 3, subType = "Guns", equipLoc = "INVTYPE_RANGEDRIGHT" }), "Profession: Engineering" },
        { "shirt", item({ classID = 4, subClassID = 0, subType = "Miscellaneous", equipLoc = "INVTYPE_BODY" }), "Profession: Tailoring" },
        { "mail", item({ classID = 4, subClassID = 3, subType = "Mail" }), "Profession" },
        { "cloak", item({ classID = 4, subClassID = 1, equipLoc = "INVTYPE_CLOAK" }), "Profession" },
        { "shield", item({ classID = 4, subClassID = 6, subType = "Shields", equipLoc = "INVTYPE_SHIELD" }), "Profession" },
        { "held in off-hand", item({ classID = 4, subClassID = 0, subType = "Miscellaneous", equipLoc = "INVTYPE_HOLDABLE" }), "Profession" },
        { "sword", item({ classID = 2, subClassID = 7, subType = "Swords", equipLoc = "INVTYPE_WEAPON" }), "Profession" },
        { "unknown class", item({ classID = false, subClassID = false }), "Profession" },
    }
    for _, case in ipairs(cases) do
        if case[2].classID == false then case[2].classID, case[2].subClassID = nil, nil end
        local c, t = moreTip({ items = { [601] = case[2] } }, { 6 })
        equal(t[2], case[3], case[1])
        noErrors(c, case[1])
    end
end)

test("TC-35b profession: never named for a source whose type is not profession, whatever the item", function()
    for _, kind in ipairs({ 1, 2, 3, 4, 5 }) do
        for _, def in ipairs({ item({ classID = 4, subClassID = 1 }), item({ classID = 2, subClassID = 19, subType = "Wands" }),
            item({ classID = 4, subClassID = 0, equipLoc = "INVTYPE_BODY" }) }) do
            local c, t = moreTip({ items = { [601] = def } }, { kind })
            local text = table.concat(t, "\n")
            check(not text:find("Tailoring", 1, true) and not text:find("Enchanting", 1, true)
                and not text:find("Profession", 1, true), "source type " .. kind .. ", got\n" .. text)
            noErrors(c, "not profession")
        end
    end
end)

test("TC-35b item line: level and type joined by a middle dot, dimmed; level 1 or 0 left out", function()
    local c, t = moreTip({ items = { [601] = item({ minLevel = 42, subType = "Leather", classID = 4, subClassID = 2,
        equipLoc = "INVTYPE_WAIST" }) } }, { 4 })
    equal(t[3], "Requires level 42 \194\183 Leather, Waist", "level and type")
    local line = GameTooltip.lines[3]
    equal(line.r .. "," .. line.g .. "," .. line.b, "0.5,0.5,0.5", "dimmed")
    for _, level in ipairs({ 1, 0 }) do
        c, t = moreTip({ items = { [601] = item({ minLevel = level, subType = "Swords", classID = 2, subClassID = 7,
            equipLoc = "INVTYPE_WEAPON" }) } }, { 4 })
        equal(t[3], "Swords, One-Hand", "level " .. level .. ": the weapon type only")
    end
    c, t = moreTip({ items = { [601] = item({ equipLoc = "INVTYPE_NOT_A_SLOT" }) } }, { 4 })
    equal(t[3], "Cloth", "a slot without a client name: the subtype alone")
    noErrors(c, "item line")
end)

test("TC-35b item line: left out with nothing loaded, then shown when the item's data arrives", function()
    local c, t = moreTip({ items = { [601] = item({ minLevel = 10, load = 1 }) } }, { 4 })
    equal(span(t, 1, 3), "Retrieving item information\nWorld Drop\nClick to check the auction house.", "nothing loaded")
    c.advance(1.1)
    t = c.tooltipTexts()
    equal(span(t, 1, 3), "Thing\nWorld Drop\nRequires level 10 \194\183 Cloth, Feet", "loaded")
    equal(requested(c, 601), 1, "asked for once")
    sentNothing(c, "item line")
    noErrors(c, "item line loads")
end)

test("TC-35b bind line: one for bind on equip, one for bind on pickup, none for other bind types", function()
    local want = { [2] = "Binds when equipped: equip it or sell it to a vendor to collect.", [1] = "Binds when picked up." }
    for _, bindType in ipairs({ 0, 1, 2, 3, 4, 7, 8 }) do
        local c, t = moreTip({ items = { [601] = item({ bindType = bindType }) } }, { 4 })
        equal(t[4], want[bindType] or "Click to check the auction house.", "bind type " .. bindType)
        noErrors(c, "bind")
    end
end)

test("TC-35b set line: the first set's name, with its label when it has one that differs", function()
    local cases = {
        { { name = "Battlegear of Might", label = "Tier 1" }, "Part of set: Battlegear of Might (Tier 1)" },
        { { name = "Battlegear of Might", label = "" }, "Part of set: Battlegear of Might" },
        { { name = "Battlegear of Might" }, "Part of set: Battlegear of Might" },
        { { name = "Dusk", label = "Dusk" }, "Part of set: Dusk" },
    }
    for _, case in ipairs(cases) do
        local c, t = moreTip({ items = { [601] = item() }, sets = { [21] = { 7, 8 } },
            setInfo = { [7] = case[1], [8] = { name = "Second" } } }, { 4 })
        equal(t[4], case[2], case[2])
        noErrors(c, "set")
    end
    for _, opts in ipairs({ { sets = { [21] = {} } }, { sets = { [21] = { 7 } } }, { noSets = true } }) do
        opts.items = { [601] = item() }
        local c, t = moreTip(opts, { 4 })
        equal(t[4], "Click to check the auction house.", "no set")
        noErrors(c, "no set")
    end
end)

test("TC-35b holiday line: for a collected and a not collected appearance, in light blue", function()
    for _, collected in ipairs({ false, true }) do
        local c, t = moreTip({ items = { [601] = item() }, holidays = { [21] = "Hallow's End" },
            collectedSource = collected and 21 or nil }, { 4 })
        local text = table.concat(t, "\n")
        check(text:find("Requires the holiday Hallow's End.", 1, true), "collected " .. tostring(collected) .. ", got\n" .. text)
        equal(text:find("World Drop", 1, true) ~= nil, not collected, "the source line only when not collected")
        for _, line in ipairs(GameTooltip.lines) do
            if line.text:find("holiday", 1, true) then equal(line.r .. "," .. line.g .. "," .. line.b, "0.53,0.67,1", "light blue") end
        end
        noErrors(c, "holiday")
    end
end)

test("TC-35b use error: the client's text for the head source, in red; nothing when empty", function()
    local c, t = moreTip({ items = { [601] = item() }, useErrors = { [21] = "Your class can't use that." } }, { 4 })
    equal(span(t, 3, 4), "Cloth, Feet\nYour class can't use that.", "the use error")
    local line = GameTooltip.lines[4]
    equal(line.r .. "," .. line.g, "1,0.125", "in red")
    c, t = moreTip({ items = { [601] = item() }, useErrors = { [21] = "" } }, { 4 })
    equal(t[4], "Click to check the auction house.", "empty: no line")
    noErrors(c, "use error")
end)

test("TC-35b other items: the short source in each form; Collected still wins", function()
    local tailored = item({ name = "Robe" })
    local mail = item({ name = "Hauberk", subType = "Mail", subClassID = 3 })
    local c, t = moreTip({ collectedSource = 26, items = { [601] = item({ name = "A" }), [602] = item({ name = "B" }),
        [603] = tailored, [604] = mail, [605] = item({ name = "E" }), [606] = item({ name = "F" }) },
        drops = { [21] = { drop("Ragnaros", "Molten Core") },
            [22] = { drop("Lucifron", "Molten Core"), drop("Magmadar", "Molten Core"), drop("Gehennas", "Molten Core") },
            [26] = { drop("Onyxia", "Onyxia's Lair") } } }, { 1, 1, 6, 6, 3, 1 })
    local text = table.concat(t, "\n")
    for _, want in ipairs({ "A | Ragnaros", "B | Lucifron +2", "Robe | Tailoring", "Hauberk | Profession",
        "E | Vendor", "F | Collected" }) do
        check(text:find(want, 1, true), want .. ", got\n" .. text)
    end
    noErrors(c, "other items")
end)

test("TC-35b limit: never more than 20 lines; the list is cut with and N more items", function()
    local types, items = {}, {}
    for i = 1, 25 do types[i], items[600 + i] = 4, item({ name = "Item " .. i }) end
    local c, t = moreTip({ items = items }, types)
    equal(#t, 20, "20 lines")
    equal(t[19], "and 12 more items", "the cut")
    equal(t[18], "Item 13 | World Drop", "the last row shown")
    equal(t[20], "Click to check the auction house.", "the hint stays last")
    -- exactly as many as fit: no cut
    types, items = {}, {}
    for i = 1, 14 do types[i], items[600 + i] = 4, item({ name = "Item " .. i }) end
    c, t = moreTip({ items = items }, types)
    equal(#t, 20, "14 items fit")
    check(not table.concat(t, "\n"):find("more items", 1, true), "no cut")
    -- a long head: nine drops, a set, a holiday, a use error, and a price kept
    types, items = {}, {}
    for i = 1, 10 do types[i], items[600 + i] = 1, item({ name = "Item " .. i, bindType = 2 }) end
    local nine = {}
    for i = 1, 9 do nine[i] = drop("Boss " .. i, "Keep") end
    c, t = moreTip({ items = items, drops = { [21] = nine }, sets = { [21] = { 7 } }, setInfo = { [7] = { name = "S" } },
        holidays = { [21] = "Brewfest" }, useErrors = { [21] = "No." } }, types)
    check(#t <= 20, "a long head: at most 20, got " .. #t .. "\n" .. table.concat(t, "\n"))
    noErrors(c, "limit")
end)

test("TC-35b fallbacks: each client string nil in turn raises nothing and shows the English text", function()
    local cases = {
        { "WARDROBE_TOOLTIP_ENCOUNTER_SOURCE", { drops = { [21] = { drop("Rag", "MC") } } }, { 1 }, "Drop: Rag (MC)" },
        { "WARDROBE_TOOLTIP_BOSS_DROP_FORMAT", { drops = { [21] = { drop("Rag", "MC") } } }, { 1 }, "Drop: Rag (MC)" },
        { "WARDROBE_TOOLTIP_BOSS_DROP_FORMAT_WITH_DIFFICULTIES", { drops = { [21] = { drop("Rag", "MC", { "Heroic" }) } } }, { 1 },
            "Drop: Rag (MC) (Heroic)" },
        { "PLAYER_LIST_DELIMITER", { drops = { [21] = { drop("Rag", "MC", { "Normal", "Heroic" }) } } }, { 1 },
            "Drop: Rag (MC) (Normal, Heroic)" },
        { "TRANSMOG_APPEARANCE_USABLE_HOLIDAY", { holidays = { [21] = "Brewfest" } }, { 4 }, "Usable only during Brewfest." },
        { "TRANSMOG_SOURCE_4", {}, { 4 }, "World Drop" },
        { "TRANSMOG_SOURCE_6", { items = { [601] = item() } }, { 6 }, "Profession: Tailoring" },
        { "TRANSMOG_SOURCE_BOSS_DROP", { drops = { [21] = { drop("Rag", "MC") } } }, { 1 }, "Drop: Rag (MC)" },
        { "INVTYPE_FEET", { items = { [601] = item() } }, { 4 }, "Cloth" },
        { "TRANSMOG_COLLECTED", { collectedSource = 21 }, { 4, 4 }, "Item 601 | Collected" },
        { "WARDROBE_OTHER_ITEMS", {}, { 4, 4 }, "Other items using this appearance:" },
        { "RETRIEVING_ITEM_INFO", { items = { [601] = item({ load = 1 }) } }, { 4 }, "Retrieving item information" },
    }
    for _, case in ipairs(cases) do
        -- the global is cleared after the fake made it and before the hover
        local name, opts = case[1], case[2]
        local types = case[3]
        local sources, sourceItems = {}, {}
        for i = 1, #types do sources[i], sourceItems[20 + i] = 20 + i, 600 + i end
        opts.appearances = { { id = 2, uiOrder = 1, sources = sources, sourceTypes = types,
            collectedSource = opts.collectedSource, classes = { [9] = true } } }
        opts.sourceItems = sourceItems
        local c, tabs = visitTwice(opts)
        tabs[1].scripts.OnClick(tabs[1])
        TC.BrowserState.SetFilter("all")
        TC.BrowserState.SelectClass(1)
        _G[name] = nil
        enter(tileFrames(c)[1])
        local text = table.concat(c.tooltipTexts(), "\n")
        check(text:find(case[4], 1, true), name .. " nil: " .. case[4] .. ", got\n" .. text)
        noErrors(c, name .. " nil")
    end
end)

-- i18n slice D: the tile tooltip's client texts follow the chosen language
test("i18n D tab: the tile tooltip's source type, Collected and slot read the chosen language under another than the client's, the client's globals in its own", function()
    local function tip(locale, language, globals)
        local c, tabs = visitTwice({ locale = locale, appearances = { { id = 2, uiOrder = 1, sources = { 21, 22 }, sourceTypes = { 4, 4 },
            collectedSource = 22, classes = { [9] = true } } }, sourceItems = { [21] = 601, [22] = 602 },
            items = { [601] = item({ equipLoc = "INVTYPE_FEET" }), [602] = item({ name = "Other" }) } })
        TC.SetLanguage(language)
        for k, v in pairs(globals or {}) do _G[k] = v end
        tabs[1].scripts.OnClick(tabs[1])
        TC.BrowserState.SetFilter("all")
        TC.BrowserState.SelectClass(1)
        enter(tileFrames(c)[1])
        noErrors(c, locale .. "/" .. language)
        return table.concat(c.tooltipTexts(), "\n")
    end
    local text = tip("enUS", "deDE")
    check(text:find("Weltbeute", 1, true), "the source type in German:\n" .. text)
    check(text:find("Other | Gesammelt", 1, true), "Collected in German:\n" .. text)
    check(text:find("Cloth, Füße", 1, true), "the slot in German, the subtype as the item gives it:\n" .. text)
    check(not text:find("World Drop", 1, true) and not text:find("Feet", 1, true), "no English left:\n" .. text)
    for _, case in ipairs({ { "enUS", "auto" }, { "enGB", "enUS" } }) do
        text = tip(case[1], case[2], { TRANSMOG_SOURCE_4 = "client world drop", TRANSMOG_COLLECTED = "client collected",
            INVTYPE_FEET = "client feet" })
        local what = case[1] .. " client, " .. case[2]
        check(text:find("client world drop", 1, true), what .. ": the client's source type:\n" .. text)
        check(text:find("Other | client collected", 1, true), what .. ": the client's Collected:\n" .. text)
        check(text:find("Cloth, client feet", 1, true), what .. ": the client's slot:\n" .. text)
    end
end)

test("TC-35b limit: the list of other items never vanishes; a long head shows fewer drops and the notice, the price lines stay", function()
    local types, items = {}, {}
    for i = 1, 5 do types[i], items[600 + i] = 1, item({ name = "Item " .. i, bindType = 2, minLevel = 40 }) end
    local nine = {}
    for i = 1, 9 do nine[i] = drop("Boss " .. i, "Keep", i == 1 and { "Heroic" } or nil) end
    -- every source alike, so whichever heads the tooltip has the longest head
    local d, s, h, u = {}, {}, {}, {}
    for i = 21, 25 do d[i], s[i], h[i], u[i] = nine, { 7 }, "Brewfest", "No." end
    local c, t = moreTip({ items = items, drops = d, sets = s, setInfo = { [7] = { name = "S" } },
        holidays = h, useErrors = u }, types)
    local frame = tileFrames(c)[1]
    leave(frame)
    c.ah.listings = { listing("Item 1", 601, 500) }
    c.click(frame.button)
    c.advance(10)
    enter(frame)
    t = c.tooltipTexts()
    local text = table.concat(t, "\n")
    check(#t <= 20, "at most 20, got " .. #t .. "\n" .. text)
    equal(t[#t - 2], "Lowest price | 5s", "the price line")
    equal(t[#t - 1], "Checked just now", "the age")
    equal(t[#t], "Click to see the items for sale.", "the hint")
    local more, shown = nil, 0
    for _, line in ipairs(t) do
        if line:find("^and %d+ more items$") then more = line end
        if line:find("^Boss %d") then shown = shown + 1 end
    end
    check(more, "the notice, got\n" .. text)
    check(text:find("and %d+ more\n"), "the drops row stays right, got\n" .. text)
    equal(text:find("and " .. (9 - shown) .. " more\n") ~= nil, true, "the drops' own count matches the drops shown")
    -- every other item is either listed or counted
    local rows = 0
    for _, line in ipairs(t) do if line:find("^[> ] +Item %d") or line:find("^[> ] Item %d") then rows = rows + 1 end end
    local n = tonumber(more:match("%d+"))
    equal(rows + n, 5, "listed rows plus the count are all the items")
    noErrors(c, "long head")
end)

test("TC-35b drops: an empty or bad difficulty adds nothing; the source line stays", function()
    local cases = {
        { { "" }, "Drop: Boss (Dungeon)" },
        { { "", "" }, "Drop: Boss (Dungeon)" },
        { { "", "Heroic" }, "Drop: Boss (Dungeon) (Heroic)" },
        { { {}, "Heroic" }, "Drop: Boss (Dungeon) (Heroic)" },
        { { 5, "Normal", false, "Heroic" }, "Drop: Boss (Dungeon) (Normal, Heroic)" },
        { { {} }, "Drop: Boss (Dungeon)" },
    }
    for _, case in ipairs(cases) do
        local c, t = moreTip({ items = { [601] = item() }, drops = { [21] = { drop("Boss", "Dungeon", case[1]) } } })
        equal(t[2], case[2], "difficulties " .. #case[1])
        equal(#c.errors, 0, "nothing reported")
        noErrors(c, "difficulties")
    end
    -- several drops: the same
    local c, t = moreTip({ items = { [601] = item() },
        drops = { [21] = { drop("A", "X", { "" }), drop("B", "Y", { {}, "Heroic" }) } } })
    equal(span(t, 2, 4), "Boss drop:\nA (X)\nB (Y) (Heroic)", "two drops")
    noErrors(c, "several")
end)

test("TC-35b profession: cloth and leather head pieces keep plain Profession; a cloth chest is still Tailoring", function()
    local cases = {
        { "cloth head", item({ classID = 4, subClassID = 1, equipLoc = "INVTYPE_HEAD" }), "Profession" },
        { "leather head", item({ classID = 4, subClassID = 2, subType = "Leather", equipLoc = "INVTYPE_HEAD" }), "Profession" },
        { "cloth chest", item({ classID = 4, subClassID = 1, equipLoc = "INVTYPE_CHEST" }), "Profession: Tailoring" },
        { "leather chest", item({ classID = 4, subClassID = 2, subType = "Leather", equipLoc = "INVTYPE_CHEST" }), "Profession: Leatherworking" },
    }
    for _, case in ipairs(cases) do
        local c, t = moreTip({ items = { [601] = case[2] } }, { 6 })
        equal(t[2], case[3], case[1])
        noErrors(c, case[1])
    end
end)

test("TC-35b awkward names: percent signs and escapes are shown verbatim and raise nothing", function()
    local boss, dungeon, difficulty = "100% |cffff0000Ra'g|r %s %d", "M%C", "He%roic"
    local c, t = moreTip({ items = { [601] = item() }, drops = { [21] = { drop(boss, dungeon, { difficulty }) } },
        sets = { [21] = { 7 } }, setInfo = { [7] = { name = "S%s" } }, holidays = { [21] = "Hal%low" } })
    equal(t[2], "Drop: " .. boss .. " (" .. dungeon .. ") (" .. difficulty .. ")", "the drop")
    check(table.concat(t, "\n"):find("Part of set: S%s", 1, true), "the set")
    check(table.concat(t, "\n"):find("Requires the holiday Hal%low.", 1, true), "the holiday")
    equal(#c.errors, 0, "nothing reported")
    noErrors(c, "awkward")
    -- several drops and the other items' short form
    c, t = moreTip({ items = { [601] = item(), [602] = item({ name = "Other" }) },
        drops = { [21] = { drop(boss, dungeon), drop("B%d", "I%s") }, [22] = { drop(boss, dungeon), drop("B%d", "I%s") } } }, { 1, 1 })
    equal(span(t, 2, 4), "Boss drop:\n" .. boss .. " (" .. dungeon .. ")\nB%d (I%s)", "several")
    check(table.concat(t, "\n"):find("Other | " .. boss:gsub("%p", "%%%0") .. " %+1"), "the short form")
    noErrors(c, "awkward several")
end)

test("TC-35b robustness: a rule that raises leaves only its line out, reported once; hovering sends nothing", function()
    local c, t = moreTip({ items = { [601] = item({ bindType = 2 }) }, holidayRaises = true, sets = { [21] = { 7 } },
        setInfo = { [7] = { name = "S" } }, useErrors = { [21] = "No." } }, { 4 })
    equal(table.concat(t, "\n"), table.concat({ "Thing", "World Drop", "Cloth, Feet",
        "Binds when equipped: equip it or sell it to a vendor to collect.", "Part of set: S", "No.",
        "Click to check the auction house." }, "\n"), "every line but the holiday")
    equal(#c.errors, 1, "reported once")
    check(c.errors[1]:find("GetSourceRequiredHoliday", 1, true), "the holiday's error: " .. tostring(c.errors[1]))
    leave(tileFrames(c)[1])
    enter(tileFrames(c)[1])
    equal(#c.errors, 1, "a second hover reports nothing more")
    -- a malformed difficulty no longer loses the source line (F3), and raises nothing
    c, t = moreTip({ items = { [601] = item() }, drops = { [21] = { { encounter = "Rag", instance = "MC", difficulties = { {} } } } } })
    equal(span(t, 1, 3), "Thing\nDrop: Rag (MC)\nCloth, Feet", "the source line stays")
    equal(#c.errors, 0, "nothing reported")
    equal(#c.misuse, 0, "no misuse")
    sentNothing(c, "hovering")
end)

-- Each line's text, with " [wrap]" after a line drawn with wrap on.
local function wrapText(lines)
    local out = {}
    for i, line in ipairs(lines) do out[i] = line.text .. (line.wrap and " [wrap]" or "") end
    return table.concat(out, "\n")
end

test("testpass F6: the tile tooltip's sentences wrap and its short lines set its width, at least 220", function()
    local useError = "Engineering (175) required to use this appearance."
    local c = moreTip({ items = { [601] = item({ bindType = 2 }) }, useErrors = { [21] = useError } }, { 4 })
    equal(wrapText(TC.BrowserState.TileTooltip(tileFrames(c)[1].appearance)), table.concat({ "Thing", "World Drop",
        "Cloth, Feet", "Binds when equipped: equip it or sell it to a vendor to collect. [wrap]", useError .. " [wrap]",
        "Click to check the auction house. [wrap]" }, "\n"), "the state: the sentences wrap, the name and the source do not")
    equal(wrapText(GameTooltip.lines), table.concat({ "Thing", "World Drop", "Cloth, Feet",
        "Binds when equipped: equip it or sell it to a vendor to collect. [wrap]", useError .. " [wrap]",
        "Click to check the auction house. [wrap]" }, "\n"), "the panel draws them so")
    equal(GameTooltip.calls.SetMinimumWidth and GameTooltip.calls.SetMinimumWidth[1], 220, "the tooltip's minimum width")
    leave(tileFrames(c)[1])
    equal(GameTooltip.calls.SetMinimumWidth[1], 0, "the minimum width given back when the tooltip hides")
    -- a kept price: the price and age lines set the width, the hint wraps
    c.ah.listings = { listing("Thing", 601, 500) }
    c.click(tileFrames(c)[1].button)
    c.advance(10)
    local lines = TC.BrowserState.TileTooltip(tileFrames(c)[1].appearance)
    equal(wrapText({ unpack(lines, #lines - 2) }), "Lowest price\nChecked just now\nClick to see the items for sale. [wrap]",
        "the price line and the age do not wrap, the hint does")
    noErrors(c, "wrap")
    -- the pending sentence wraps
    bootState({ bags = { [0] = { 10101 } } })
    TC.BrowserState.SetBags(TC.Appearances.ReadBags())
    TC.BrowserState.Refresh()
    lines = TC.BrowserState.TileTooltip({ id = 1010, slot = "head", category = 1 })
    local pendingLine
    for _, line in ipairs(lines) do
        if line.text == "In your bags: equip it or sell it to a vendor to collect." then pendingLine = line end
    end
    check(pendingLine and pendingLine.wrap, "the pending sentence wraps")
end)

---------------------------------------------------------------- Bought, not collected (TC-39)

-- The default 370 Head appearances (1001 to 1005 collected); item <id>*10+1
-- carries appearance <id>. bags: the backpack's item ids.
local function pendingState(bags, opts)
    opts = opts or {}
    opts.bags = { [0] = bags or {} }
    local c = bootState(opts)
    TC.BrowserState.SetBags(TC.Appearances.ReadBags())
    TC.BrowserState.Refresh()
    return c
end
local function bagsChanged(c, bags)
    c.bags[0] = bags
    TC.BrowserState.SetBags(TC.Appearances.ReadBags())
end
-- A tile of the current view by appearance id, on any page.
local function anyTile(id)
    local S = TC.BrowserState
    while S.View().page > 1 do S.PreviousPage() end
    repeat
        for _, tile in ipairs(S.View().tiles) do
            if tile.appearance and tile.appearance.id == id then return tile end
        end
        local was = S.View().page
        S.NextPage()
    until S.View().page == was
end

test("TC-39 bags: an item in the bags whose appearance is not collected makes it pending; removing it ends that", function()
    local c = pendingState({ 10101, false, 10011 })
    TC.BrowserState.SetFilter("all")
    equal(anyTile(1010).pending, true, "1010, its item in the bags")
    equal(anyTile(1001).pending, nil, "1001 is collected: never pending")
    equal(anyTile(1001).collected, true, "1001 collected")
    equal(anyTile(1011).pending, nil, "1011, nothing in the bags")
    bagsChanged(c, { false, false, 10011 })
    equal(anyTile(1010).pending, nil, "1010 after its item left the bags")
    noErrors(c, "bags")
    sentNothing(c, "bags")
end)

-- ledger (slice B): the sweep view left pending looks out; with its
-- filters in the one view a pending look is not collected and stays, with
-- its bag mark (Bought, not collected narrows to it), and the mark goes
-- when its bag item goes; the count counts it
test("TC-39 sweep: a pending appearance stays under the sweep's filters with its mark, which goes with its bag item", function()
    local c = scanState(SAMPLE, { bags = { [0] = { 10201, 10011 } } })
    TC.BrowserState.SetBags(TC.Appearances.ReadBags())
    sweep()
    c.advance(10)
    local v = TC.BrowserState.View()
    equal(tileIDs(v), "1020,1030,1010", "tiles with the pending 1020")
    equal(v.tiles[1].pending, true, "1020 carries the mark")
    equal(v.count, "3 appearances, 3 for sale", "count text")
    TC.BrowserState.SetFilter("pending")
    equal(tileIDs(TC.BrowserState.View()), "1020", "Bought, not collected with For sale only")
    TC.BrowserState.SetFilter("notCollected")
    bagsChanged(c, { 10011 })
    v = TC.BrowserState.View()
    equal(tileIDs(v), "1020,1030,1010", "1020 once its item left the bags, not collected")
    equal(v.tiles[1].pending, nil, "no mark")
    equal(v.count, "3 appearances, 3 for sale", "count text after")
    noErrors(c, "sweep")
end)

-- buyWhole, then the purchase of Willow Boots (appearance 1) completed.
local function bought(opts)
    local c = buyWhole(opts)
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(0.25)
    return c
end
local function wholeTile(id)
    for _, tile in ipairs(TC.BrowserState.View().tiles) do
        if tile.appearance and tile.appearance.id == id then return tile end
    end
end

test("TC-39 bought: a completed purchase makes the appearance pending at once, through closing and reopening", function()
    local c = buyWhole()
    equal(wholeTile(1).pending, nil, "not pending before the purchase")
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(0.25)
    check(not dialogShown(c), "the purchase completed")
    equal(wholeTile(1).pending, true, "pending at once")
    equal(wholeTile(2).pending, nil, "the other appearance")
    c.closeAuction()
    c.openAuction()
    c.tabs[1].scripts.OnClick(c.tabs[1])
    equal(wholeTile(1).pending, true, "pending after the window closed and opened again")
    noErrors(c, "bought")
end)

test("TC-39 bought: the collection event that marks it collected ends pending; collected on receipt leaves no mark", function()
    local c = bought()
    equal(wholeTile(1).pending, true, "pending")
    c.collectedSources[11] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    TC.BrowserState.SetFilter("all")
    equal(wholeTile(1).pending, nil, "not pending once collected")
    equal(wholeTile(1).collected, true, "collected")
    -- collected on receipt: the collection event arrives with the purchase
    c = buyWhole()
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.collectedSources[11] = true
    c.advance(0.25)
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    TC.BrowserState.SetFilter("all")
    equal(wholeTile(1).pending, nil, "no pending mark")
    equal(wholeTile(1).collected, true, "collected")
    c.closeAuction()
    c.openAuction()
    c.tabs[1].scripts.OnClick(c.tabs[1])
    TC.BrowserState.SetFilter("all")
    equal(wholeTile(1).pending, nil, "nor on the next visit")
    noErrors(c, "collected on receipt")
end)

local IN_BAGS = "In your bags: equip it or sell it to a vendor to collect."
local BOUGHT = "Bought: take it from the mailbox, then equip it or sell it to a vendor to collect."

test("TC-39 tooltip and flyout: each sentence, before the price lines and in the head in the place of Collected", function()
    local c = bought()
    local appearance = TC.BrowserState.View().list.appearance
    equal(appearance.id, 1, "the open flyout is the bought appearance")
    local tip = stateTip(appearance)
    local at, price = tip:find(BOUGHT, 1, true), tip:find("Lowest price", 1, true)
    check(at and price and at < price, "the bought sentence before the price lines, got\n" .. tip)
    equal(TC.BrowserState.View().list.pendingText, BOUGHT, "the flyout's head")
    equal(TC.BrowserState.View().list.collected, false, "not Collected")
    -- the item reached the bags: the bag sentence wins
    c.bags[0] = { 501 }
    TC.BrowserState.SetBags(TC.Appearances.ReadBags())
    tip = stateTip(appearance)
    at, price = tip:find(IN_BAGS, 1, true), tip:find("Lowest price", 1, true)
    check(at and price and at < price and not tip:find(BOUGHT, 1, true), "the bag sentence, got\n" .. tip)
    equal(TC.BrowserState.View().list.pendingText, IN_BAGS, "the flyout's head, in the bags")
    -- not pending: no sentence
    local other = stateTip(wholeTile(2).appearance)
    check(not other:find(IN_BAGS, 1, true) and not other:find(BOUGHT, 1, true), "no sentence on another tile")
    -- a bag item with no result kept: the sentence, then the click hint
    c = pendingState({ 10101 })
    tip = stateTip(tileOf(1010).appearance)
    check(tip:find(IN_BAGS .. "\nClick to check the auction house.", 1, true), "bags without a result, got\n" .. tip)
    noErrors(c, "tooltip")
    sentNothing(c, "tooltip")
end)

test("TC-39 flyout: a pending appearance can be bought again from the catalogue's flyout", function()
    local c = bought()
    c.advance(5)
    local v = TC.BrowserState.View()
    equal(v.list.appearance.id, 1, "the flyout stays open")
    equal(v.list.pendingText, BOUGHT, "pending")
    check(v.list.rows[1] and v.list.rows[1].buy and v.list.rows[1].buy.enabled, "Buy offered again")
    noErrors(c, "buy again")
end)

local PENDING_SHOW = "Bought, not collected"
local function showNames(v)
    local out = {}
    for i, e in ipairs(v.filters) do out[i] = e.name end
    return table.concat(out, ",")
end

test("TC-39 Show: Bought, not collected is offered only while something is pending, narrows, not in For sale, reset", function()
    local c = pendingState({}, { appearances = manySlots() })
    local S = TC.BrowserState
    equal(showNames(S.View()), "All,Collected,Not collected", "nothing pending: not offered")
    -- pending in another slot (legs 2005) is enough to offer it
    bagsChanged(c, { 20051 })
    equal(showNames(S.View()), "All,Collected,Not collected," .. PENDING_SHOW, "pending in legs: offered on head")
    S.SetFilter("pending")
    local v = S.View()
    equal(tileIDs(v), "", "no head appearance pending")
    equal(v.count, "0 appearances", "count")
    check(v.empty and v.empty.text == "No Head appearance for Warlock is bought and not collected.", "empty state, got "
        .. tostring(v.empty and v.empty.text))
    bagsChanged(c, { 20051, 10201, 10101, 10011 })
    v = S.View()
    equal(tileIDs(v), "1010,1020", "the pending head appearances, in the list's order; collected 1001 not")
    equal(v.count, "2 appearances", "count")
    equal(v.filter, PENDING_SHOW, "the filter")
    check(v.filters[4].selected, "the choice marked")
    equal(v.filtersChanged, true, "a choice differs from the start")
    S.SelectSlot("legs")
    equal(tileIDs(S.View()), "2005", "legs: the pending legs appearance")
    -- ledger (slice B): offered with For sale only too and combines with it
    -- (it was not offered in the sweep view); Reset returns to the default
    -- Show, Not collected (slice G; was All)
    S.SetForSaleOnly(true)
    equal(showNames(S.View()), "All,Collected,Not collected," .. PENDING_SHOW, "offered with For sale only")
    equal(S.View().filter, PENDING_SHOW, "and kept with it")
    S.ResetFilters()
    v = S.View()
    equal(v.filter, "Not collected", "Reset filters returns to the default")
    equal(v.forSaleOnly, false, "and For sale only off")
    equal(v.filtersChanged, false, "at the start")
    noErrors(c, "show")
end)

local PENDING_TEXTURE = "Interface\\PaperDollInfoFrame\\UI-GearManager-ItemIntoBag"

test("TC-39 whole: the bags are read when the tab is shown and once per bag event while shown, never hidden or per frame", function()
    local c, tabs = visitTwice({ bags = { [0] = { 10101 } } })
    equal(c.bagReads, 0, "reads before the tab is selected")
    c.fire("BAG_UPDATE_DELAYED")
    equal(c.bagReads, 0, "reads for a bag event before the tab is selected")
    tabs[1].scripts.OnClick(tabs[1])
    -- one read walks the backpack and the equipped bags 0 to 5
    equal(c.bagReads, 6, "one read on showing the tab")
    c.advance(5)
    equal(c.bagReads, 6, "no read per frame")
    local requests, itemInfo = #c.loadRequests, c.itemInfoCalls
    c.bags[0] = { 10201, 10301 }
    c.fire("BAG_UPDATE_DELAYED")
    equal(c.bagReads, 12, "one read per bag event")
    equal(#c.loadRequests, requests, "item data asked by the read")
    equal(c.itemInfoCalls, itemInfo, "C_Item.GetItemInfo calls by the read")
    selectBuy()
    check(not tabs[1].frameRef:IsShown(), "the panel hidden on Buy")
    c.fire("BAG_UPDATE_DELAYED")
    equal(c.bagReads, 12, "no read while hidden")
    tabs[1].scripts.OnClick(tabs[1])
    equal(c.bagReads, 18, "a read on showing the tab again")
    c.closeAuction()
    c.fire("BAG_UPDATE_DELAYED")
    equal(c.bagReads, 18, "no read once the window closed")
    noErrors(c, "bag reads")
    sentNothing(c, "bag reads")
end)

test("TC-39 whole: a pending tile carries the bag mark at its top right; the flyout head and the funnel say it", function()
    local c = buyWhole({ client = { bags = { [0] = {} } } })
    local frames = tileFrames(c)
    local mark = frames[1].pendingMark
    check(mark, "the tile has the mark")
    equal(mark.calls.SetTexture[1], PENDING_TEXTURE, "the owner's texture")
    equal(mark.width .. "x" .. mark.height, "16x16", "its size")
    equal(mark.points[1].point .. "/" .. mark.points[1].relativePoint, "TOPRIGHT/TOPRIGHT", "at the top right")
    equal(mark.points[1].x .. "," .. mark.points[1].y, frames[1].check.points[1].x .. "," .. frames[1].check.points[1].y,
        "where the collected check sits")
    check(not visible(mark), "no mark before the purchase")
    check(not textShown(c, BOUGHT), "no sentence in the head before the purchase")
    local texts = openMenu(c, funnelOf(c))
    check(not table.concat(texts, "|"):find(PENDING_SHOW, 1, true), "no Bought choice before the purchase")
    funnelOf(c):CloseMenu()
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(5)
    check(visible(frames[1].pendingMark), "the mark after the purchase")
    check(not visible(frames[1].check), "no collected check with it")
    check(not visible(frames[2].pendingMark), "no mark on the other tile")
    check(textShown(c, BOUGHT), "the sentence in the flyout's head")
    check(not textShown(c, "Collected"), "not Collected")
    local _, choose = openMenu(c, funnelOf(c))
    check(choose(PENDING_SHOW), "the Bought choice in the funnel's menu")
    -- ledger (slice B): the count says how many are for sale
    check(textShown(c, "1 appearance, 1 for sale"), "the count after choosing it")
    -- the bag event: the item reached the bags
    c.bags[0] = { 501 }
    c.fire("BAG_UPDATE_DELAYED")
    check(textShown(c, IN_BAGS), "the bag sentence in the flyout's head")
    -- collected: the mark goes and the check shows
    c.collectedSources[11] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    TC.BrowserState.SetFilter("all")
    check(not visible(frames[1].pendingMark) and visible(frames[1].check), "collected: the check, no mark")
    noErrors(c, "mark")
end)

test("TC-39 whole: without the container API or the mark's file nothing raises and only the purchase counts", function()
    local c = buyWhole({ client = { noContainer = true, fileIDs = {} } })
    c.fire("BAG_UPDATE_DELAYED")
    equal(tileFrames(c)[1].pendingMark, nil, "no mark made when the file does not load")
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(5)
    equal(TC.BrowserState.View().list.pendingText, BOUGHT, "the purchase still counts")
    noErrors(c, "no container API")
    c = buyWhole({ client = { fileIDs = { [PENDING_TEXTURE] = 1 } } })
    check(tileFrames(c)[1].pendingMark, "a mark made when the file loads")
    noErrors(c, "with the file")
end)

---------------------------------------------------------------- TC-39 fixes (F1 to F5)

-- The flyout head's geometry: the pending sentence's bottom, the first row's
-- top and the flyout's own top and height, all in units below the flyout's top.
local function headGeometry(c, sentence)
    local fly = itemListFrame(c)
    local row = rowBuy(c).parent
    local function lineHeight(w) return w.GetStringHeight and w:GetStringHeight() or 12 end
    local geometry = { height = fly.height, rowTop = -row.points[1].y, top = -fly.points[1].y }
    local s = sentence and find(c, function(w) return w.text == sentence and visible(w) end)
    if s then
        local typeText = s.points[1].relativeTo
        geometry.sentenceTop = -typeText.points[1].y + lineHeight(typeText) - s.points[1].y
        geometry.sentenceBottom = geometry.sentenceTop + (s.GetStringHeight and s:GetStringHeight() or 48)
    end
    return geometry
end

test("TC-39 F1 flyout head: it follows the pending sentence's height, the rows and foot after it", function()
    local c = buyWhole()
    local none = headGeometry(c)
    equal(none.rowTop, 66, "no line: the head as before")
    equal(none.height, 66 + 40 + 28, "no line: the flyout as before")
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(5)
    local g = headGeometry(c, BOUGHT)
    check(g.rowTop > g.sentenceBottom, "the first row (" .. g.rowTop .. ") below the sentence (" .. tostring(g.sentenceBottom) .. ")")
    equal(g.rowTop - g.sentenceBottom, 66 - 38, "the gap as with one line of Collected")
    equal(g.height, g.rowTop + 40 + 28, "the rows and the foot follow")
    check(g.top + g.height <= 438, "it ends at or above the grid's bottom")
    -- the shorter bag sentence takes fewer lines
    c.bags[0] = { 501 }
    c.fire("BAG_UPDATE_DELAYED")
    local short = headGeometry(c, IN_BAGS)
    check(short.rowTop < g.rowTop and short.rowTop > short.sentenceBottom, "three lines: a smaller head, still below the text")
    -- collected: one line, the head as before
    TC.BrowserState.SetFilter("all")
    check(TC.BrowserState.View().list, "the flyout stays open")
    c.collectedSources[11] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    local done = headGeometry(c, "Collected")
    equal(done.rowTop, 66, "Collected: the head as before")
    equal(done.height, 66 + 40 + 28, "Collected: the flyout as before")
    noErrors(c, "head")
end)

test("TC-39 F1 flyout head: without GetStringHeight the head has room for four lines", function()
    local c = buyWhole({ client = { noStringHeight = true } })
    openDialog(c)
    c.click(dialogOf(c).buyButton)
    c.advance(5)
    local g = headGeometry(c, BOUGHT)
    check(g.rowTop > g.sentenceBottom, "the first row below four lines")
    equal(g.rowTop, 66 + 36, "the fixed allowance")
    noErrors(c, "no GetStringHeight")
end)

-- ledger (slice B): pending is read from the tile's mark and from Bought,
-- not collected with For sale only, as the sweep's filters keep pending
-- looks now (the sweep view left them out)
test("TC-39 F2 bought, seen in the bags, then gone: no longer pending, its mark gone", function()
    local c = scanState(SAMPLE, { bags = { [0] = {} } })
    local S = TC.BrowserState
    S.SetBags(TC.Appearances.ReadBags())
    sweep()
    c.advance(10)
    local a = { id = 1020 }
    local function pendingIDs()
        S.SetFilter("pending")
        local ids = tileIDs(S.View())
        S.SetFilter("notCollected")
        return ids
    end
    S.BuyFinished("completed", { appearance = a })
    equal(pendingIDs(), "1020", "pending from the purchase")
    equal(tileOf(1020).pending, true, "its mark")
    check(stateTip(a):find(BOUGHT, 1, true), "the mailbox sentence")
    bagsChanged(c, { 10201 })
    equal(pendingIDs(), "1020", "in the bags: still pending")
    check(stateTip(a):find(IN_BAGS, 1, true), "the bag sentence")
    bagsChanged(c, { 10011 })
    equal(pendingIDs(), "", "gone from the bags, not collected: not pending")
    equal(tileOf(1020).pending, nil, "no mark")
    local tip = stateTip(a)
    check(not tip:find(BOUGHT, 1, true) and not tip:find(IN_BAGS, 1, true), "no sentence, got\n" .. tip)
    bagsChanged(c, {})
    equal(tileOf(1020).pending, nil, "later reads change nothing")
    -- bought again: pending again
    S.BuyFinished("completed", { appearance = a })
    equal(tileOf(1020).pending, true, "a second purchase counts")
    noErrors(c, "seen then gone")
end)

test("TC-39 F2 bought and never in the bags: still pending after several bag reads", function()
    local c = pendingState({})
    local S = TC.BrowserState
    local a = anyTile(1010).appearance
    S.BuyFinished("completed", { appearance = a })
    for _, bags in ipairs({ { 10011 }, {}, { 10011, 10021 }, {} }) do bagsChanged(c, bags) end
    check(stateTip(a):find(BOUGHT, 1, true), "still the mailbox sentence, got\n" .. stateTip(a))
    equal(anyTile(1010).pending, true, "still pending")
    noErrors(c, "never in the bags")
end)

test("TC-39 F3 a collected check that raises leaves the pending state as it was, reported once", function()
    local c = pendingState({})
    local S = TC.BrowserState
    local a = anyTile(1010).appearance
    c.collectedRaises = true
    S.BuyFinished("completed", { appearance = a })
    equal(#c.errors, 1, "reported once")
    check(c.errors[1]:find("PlayerHasTransmogItemModifiedAppearance", 1, true), "the error: " .. tostring(c.errors[1]))
    check(S.lastError ~= nil, "kept for a developer")
    equal(anyTile(1010).pending, nil, "pending as it was: not")
    bagsChanged(c, { 10101 })
    equal(#c.errors, 1, "the bag read reports nothing more")
    equal(anyTile(1010).pending, nil, "still as it was")
    c.collectedRaises = false
    bagsChanged(c, { 10101 })
    equal(anyTile(1010).pending, true, "pending once the check works")
    equal(#c.errors, 1, "no further report")
end)

-- ledger (slice B): the sweep view's "Nothing left to buy" empty state is
-- removed with the sweep view (spec 1): its looks stay in the list, each
-- with its bag mark, so nothing is empty; Bought, not collected with For
-- sale only lists them all
test("TC-39 F4 every look for sale pending: they stay under the sweep's filters, each marked", function()
    local c = scanState(SAMPLE, { bags = { [0] = { 10101, 10201, 10301 } } })
    local S = TC.BrowserState
    S.SetBags(TC.Appearances.ReadBags())
    sweep()
    c.advance(10)
    local v = S.View()
    equal(tileIDs(v), "1020,1030,1010", "the pending looks for sale")
    for _, tile in ipairs(v.tiles) do equal(tile.pending, true, tile.appearance.id .. " marked") end
    equal(v.empty, nil, "no empty state")
    S.SetFilter("pending")
    equal(tileIDs(S.View()), "1020,1030,1010", "Bought, not collected with For sale only")
    bagsChanged(c, {})
    v = S.View()
    equal(v.empty and v.empty.title, "No matches", "none pending: the Show empty state")
    noErrors(c, "all pending")
end)

test("TC-39 F5 the Bought, not collected choice goes once the last pending look is collected", function()
    local c = bought()
    local S = TC.BrowserState
    S.SetFilter("all")
    equal(showNames(S.View()), "All,Collected,Not collected," .. PENDING_SHOW, "offered while pending")
    c.collectedSources[11] = true
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    equal(showNames(S.View()), "All,Collected,Not collected", "not offered after")
    noErrors(c, "choice gone")
end)

test("TC-39 F5 the pending mark does not stay on a reused tile frame after a page turn", function()
    local c, tabs = visitTwice({ bags = { [0] = { 10101 } } })
    tabs[1].scripts.OnClick(tabs[1])
    local S = TC.BrowserState
    S.SetFilter("all")
    while S.View().page > 1 do S.PreviousPage() end
    local marked, pages = 0, 0
    local page
    repeat
        pages = pages + 1
        page = S.View().page
        local here = 0
        for _, tile in ipairs(S.View().tiles) do if tile.appearance and tile.appearance.id == 1010 then here = 1 end end
        local marks = 0
        for _, frame in ipairs(tileFrames(c)) do
            if frame.pendingMark and visible(frame.pendingMark) then
                marks = marks + 1
                equal(frame.appearance.id, 1010, "a mark only on the pending look")
            end
        end
        equal(marks, here, "page " .. page .. ": the mark follows the look")
        marked = marked + marks
        S.NextPage()
    until S.View().page == page
    check(pages > 1 and marked == 1, "several pages, the mark on one: " .. pages .. "/" .. marked)
    noErrors(c, "page turn")
end)

test("TC-39 F5 the longest tooltip stays within 20 lines, pending lines in, price lines last", function()
    local appearance1, sourceItems, items = { id = 1, uiOrder = 2, sources = { 11 }, sourceTypes = { 4 }, classes = { [9] = true } },
        { [11] = 501, [21] = 601 }, { [501] = { name = "Willow Boots", quality = 2, bindType = 2, subType = "Cloth" },
            [601] = { name = "Ivy Boots", quality = 2, bindType = 2, subType = "Cloth" } }
    for i = 1, 24 do
        appearance1.sources[#appearance1.sources + 1], appearance1.sourceTypes[#appearance1.sourceTypes + 1] = 100 + i, 4
        sourceItems[100 + i], items[700 + i] = 700 + i, { name = "Item " .. i, quality = 2, bindType = 1, subType = "Cloth" }
    end
    local c = bought({ client = { appearances = { appearance1,
        { id = 2, uiOrder = 1, sources = { 21 }, classes = { [9] = true } } }, sourceItems = sourceItems, items = items } })
    local tip = stateTip(wholeTile(1).appearance)
    local lines = {}
    for line in (tip .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
    check(#lines <= 20, "at most 20 lines, got " .. #lines .. "\n" .. tip)
    check(tip:find("more items", 1, true), "the list was cut, got\n" .. tip)
    local at, price
    for i, line in ipairs(lines) do
        if line == BOUGHT then at = i end
        if line:find("Lowest price", 1, true) then price = i end
    end
    check(at and price and at < price and price >= #lines - 2, "the sentence, then the price lines last, got\n" .. tip)
    noErrors(c, "longest tooltip")
end)

---------------------------------------------------------------- Item tooltip (TC-15)

-- The item tooltip's fixture, feet on the Warlock (cloth): appearance 1 is
-- collected through the cloth 501 and also carried by the plate 502;
-- appearance 2 is not collected (503 plate, bind on equip, data after 1 s;
-- 504 leather, bind on pickup; 505 mail, bind on equip); appearance 3 has
-- ten items of every source form (source ids descending, the fake's sort);
-- appearance 4 is grey 701 and white 702; 800 is a non-gear item that
-- carries appearance 5; 950 is gear with no appearance.
local BIND_SENTENCE = "Binds when equipped: equip it or sell it to a vendor to collect."
local function tipFixture(opts)
    local feet = Fake.CATEGORIES.Feet
    local function boots(name, subClassID, quality, bindType, extra)
        local d = { name = name, quality = quality, bindType = bindType, subType = "Boots", classID = 4,
            subClassID = subClassID, equipLoc = "INVTYPE_FEET" }
        for k, v in pairs(extra or {}) do d[k] = v end
        return d
    end
    local items = {
        [501] = boots("Felcloth Boots", 1, 2, 2), [502] = boots("Plate Sabatons", 4, 2, 1),
        [503] = boots("Iron Greaves", 4, 2, 2, { load = 1 }), [504] = boots("Leather Treads", 2, 3, 1),
        [505] = boots("Mail Boots", 3, 2, 2),
        [601] = boots("Willow Boots", 1, 2, 1), [602] = boots("Hogger's Boots", 2, 3, 1),
        [603] = boots("Vendor Boots", 3, 1, 1), [604] = boots("Tailored Boots", 1, 2, 1),
        [605] = boots("Linked Boots", 3, 2, 1), [606] = boots("Far Boots", 1, 2, 2, { load = "never" }),
        [607] = boots("World Boots A", 1, 2, 2), [608] = boots("World Boots B", 1, 2, 2),
        [609] = boots("World Boots C", 1, 2, 2), [610] = boots("World Boots D", 1, 2, 2),
        [701] = boots("Tattered Shoes", 1, 0, 0), [702] = boots("Plain Shoes", 1, 1, 0),
        [800] = { name = "Hearthstone", quality = 1, bindType = 1, subType = "Junk", classID = 15, subClassID = 0,
            equipLoc = "" },
        [950] = boots("Odd Boots", 1, 2, 2),
        -- appearance 6: white 711 and green 712, quality known after 1 s
        [711] = boots("Late White", 1, 1, 0, { load = 1 }), [712] = boots("Late Green", 1, 2, 0, { load = 1 }),
    }
    local sourceItems = { [11] = 501, [12] = 502, [21] = 503, [22] = 504, [23] = 505, [41] = 701, [42] = 702,
        [51] = 800, [61] = 711, [62] = 712 }
    for i = 0, 9 do sourceItems[40 - i] = 601 + i end
    local o = {
        appearances = {
            { id = 1, uiOrder = 5, category = feet, sources = { 11, 12 }, collectedSource = 11 },
            { id = 2, uiOrder = 4, category = feet, sources = { 21, 22, 23 } },
            { id = 3, uiOrder = 3, category = feet, sources = { 40, 39, 38, 37, 36, 35, 34, 33, 32, 31 },
                sourceTypes = { 4, 1, 3, 6, 6, 4, 4, 4, 4, 4 } },
            { id = 4, uiOrder = 2, category = feet, sources = { 41, 42 } },
            { id = 5, uiOrder = 1, category = feet, sources = { 51 } },
            { id = 6, uiOrder = 0, category = feet, sources = { 61, 62 } },
        },
        items = items, sourceItems = sourceItems,
        drops = { [39] = { { encounter = "Hogger", instance = "Elwynn Forest" } } },
    }
    local unloaded = opts and opts.unloaded
    for k, v in pairs(opts or {}) do o[k] = v end
    o.unloaded = nil
    local c = boot(o)
    -- unloaded: the tooltip is shown before ADDON_LOADED has bound the settings
    if not unloaded then c.fire("ADDON_LOADED", "TransmogChecker") end
    return c
end
local function itemLink(itemID)
    return ("|cff1eff00|Hitem:%d::::::::60:9::::::|h[Item %d]|h|r"):format(itemID, itemID)
end
-- A line without its colour codes.
local function plain(text)
    return (text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
end
-- The tooltip's lines for the item, as plain text.
local function tipLines(c, itemID, tooltip)
    local out = {}
    for i, line in ipairs(c.hoverItem(itemLink(itemID), tooltip)) do out[i] = plain(line) end
    return out
end
local function tipNoErrors(c, what)
    noErrors(c, what)
    sentNothing(c, what)
    equal(#c.forbidden, 0, what .. ": forbidden calls: " .. table.concat(c.forbidden, ", "))
end
-- slice D1: in a block of its own, for the 200-local limit of the main chunk
do

-- The tooltip's lines in compact notation: each line's colour as RRGGBB
-- ("-" for none), its text with the marks as [check] and [bag], and for a
-- double line " | " and the right side the same way.
local function hexOf(r, g, b)
    if not r then return "-" end
    local function byte(v) return math.floor(v * 255 + 0.5) end
    return ("%02X%02X%02X"):format(byte(r), byte(g), byte(b))
end
local function marked(text)
    text = text or ""
    text = text:gsub("|T[^|]*ReadyCheck%-Ready[^|]*|t ?", "[check]")
    return (text:gsub("|T[^|]*UI%-GearManager%-ItemIntoBag[^|]*|t ?", "[bag]"))
end
local function fmtLine(line)
    local s = hexOf(line.r, line.g, line.b) .. ":" .. marked(line.text)
    if line.right and line.rightShown ~= false then s = s .. " | " .. hexOf(line.rr, line.rg, line.rb) .. ":" .. marked(line.right) end
    return s
end
-- The item shown in the tooltip (GameTooltip by default), its lines
-- formatted and joined by newlines. bag: true for the backpack, a bag
-- index, or "unknown" for a bag item whose info has no bag index; its
-- primary info as the client's SetBagItem(bag, slot) makes it
-- (TooltipDataHandler.lua:495-503: getterName, getterArgs = SafePack(...)).
local function shown(c, itemID, bag, tooltip)
    tooltip = tooltip or GameTooltip
    local info
    if bag == "unknown" then
        info = { getterName = "GetBagItem" }
    elseif bag then
        info = { getterName = "GetBagItem", getterArgs = { bag == true and 0 or bag, 1, n = 2 } }
    end
    c.hoverItem(itemLink(itemID), tooltip, info)
    local out = {}
    for i, line in ipairs(tooltip.lines) do out[i] = fmtLine(line) end
    return table.concat(out, "\n")
end
-- The status line of an item with no game lines (the second, after the blank line).
local function statusOf(c, itemID)
    c.hoverItem(itemLink(itemID))
    local line = GameTooltip.lines[2]
    return line and fmtLine(line) or nil
end
local GREEN, ORANGE, WHITE, GOLD, GREY = "19FF19", "FF7F00", "FFFFFF", "FFD100", "808080"
local COLLECTED = GREEN .. ":[check]Collected"
local function notCollected(source) return ORANGE .. ":Not collected" .. (source and (" | " .. WHITE .. ":" .. source) or "") end
local IN_BAGS = "In your bags: equip it or sell it to a vendor to collect."
local BOUGHT_TEXT = "Bought: take it from the mailbox, then equip it or sell it to a vendor to collect."

test("TC-15 the status: Collected with the check from this item or another, Not collected in orange with the item's source", function()
    local c = tipFixture()
    equal(statusOf(c, 501), COLLECTED, "501: its own source is collected")
    equal(statusOf(c, 502), COLLECTED, "502: collected through another item looks the same")
    equal(statusOf(c, 504), notCollected("World Drop"), "504: not collected")
    equal(GameTooltip.lines[1].text, " ", "a blank line first")
    tipNoErrors(c, "statuses")
end)

test("TC-15 a look collected through an item of another armor type is collected; plate on a cloth class is never not collectable", function()
    local c = tipFixture()
    equal(statusOf(c, 502), COLLECTED, "plate 502, collected through cloth 501")
    equal(#tipLines(c, 503), 0, "plate 503: no line until its quality is known (skip greys on)")
    c.advance(1.1)
    equal(statusOf(c, 503), notCollected("World Drop"), "plate 503 on the Warlock")
    for _, itemID in ipairs({ 501, 502, 503, 504, 505, 601, 602, 603, 604, 605, 606, 607 }) do
        for _, line in ipairs(tipLines(c, itemID)) do
            check(not line:find("COLLECTABLE", 1, true) and not line:find("LEVEL", 1, true)
                and not line:find("No transmog info", 1, true), itemID .. ": no class or level line, got " .. line)
        end
    end
    tipNoErrors(c, "armor types")
end)

test("TC-15 the bind sentence: only on a bind-on-equip item not collected, once its data is in, white and wrapping", function()
    local c = tipFixture()
    c.hoverItem(itemLink(505))
    equal(fmtLine(GameTooltip.lines[3]), WHITE .. ":" .. BIND_SENTENCE, "505, bind on equip, loaded")
    equal(GameTooltip.lines[3].wrap, true, "the sentence wraps")
    for _, line in ipairs(tipLines(c, 504)) do check(not line:find("Binds", 1, true), "504 binds on pickup: no sentence") end
    equal(#tipLines(c, 501), 2, "501 binds on equip but is collected: the blank and the status")
    equal(#tipLines(c, 503), 0, "503 before its data: no line, its quality is unknown")
    c.advance(1.1)
    c.hoverItem(itemLink(503))
    equal(fmtLine(GameTooltip.lines[3]), WHITE .. ":" .. BIND_SENTENCE, "503 once its data is in")
    tipNoErrors(c, "bind sentence")
end)

-- fix D F2: ItemRefTooltip (a clicked chat link) is annotated now; this
-- test asserted it got nothing. Comparison, shopping and embedded tooltips
-- still get nothing.
test("TC-15 no line for an item with no appearance, a non-gear item, or a comparison, shopping or embedded tooltip", function()
    local c = tipFixture()
    equal(#tipLines(c, 950), 0, "950 has no appearance")
    equal(#tipLines(c, 800), 0, "800 is not gear")
    for _, name in ipairs({ "ShoppingTooltip1", "ShoppingTooltip2", "ItemRefShoppingTooltip1", "EmbeddedItemTooltipTooltip" }) do
        equal(#tipLines(c, 501, c.newTooltip(name)), 0, name)
    end
    equal(statusOf(c, 501), COLLECTED, "GameTooltip still")
    tipNoErrors(c, "no line")
end)

test("TC-15 grey and white items: silent with skip greys on (the default), annotated with it off", function()
    local c = tipFixture()
    equal(TC.Config.skipPoorAndCommon, true, "on by default")
    equal(#tipLines(c, 701), 0, "grey, skip on")
    equal(#tipLines(c, 702), 0, "white, skip on")
    SlashCmdList.TC("skipgreys")
    equal(statusOf(c, 701), notCollected("World Drop"), "grey, skip off")
    equal(statusOf(c, 702), notCollected("World Drop"), "white, skip off")
    SlashCmdList.TC("skipgreys")
    equal(#tipLines(c, 701), 0, "grey, skip on again")
    tipNoErrors(c, "greys")
end)

test("TC-15 Full's other items: Collections' header, at most 3 rows of 9 then and N more items, each with its short source", function()
    local c = tipFixture()
    equal(shown(c, 601), table.concat({ "-: ", notCollected("World Drop"), "-: ", GOLD .. ":Other items using this appearance:",
        "FFFFFF:Hogger's Boots | FFFFFF:Hogger", "FFFFFF:Vendor Boots | FFFFFF:Vendor", "FFFFFF:Tailored Boots | FFFFFF:Tailoring",
        GREY .. ":and 6 more items" }, "\n"), "601's lines")
    for i = 5, 8 do equal(GameTooltip.lines[i].leftOffset, 12, "row " .. i .. " indented") end
    tipNoErrors(c, "other items")
end)

test("TC-15 other items set to Always: a collected look lists its other items too, Collected in green", function()
    local c = tipFixture()
    equal(shown(c, 502), "-: \n" .. COLLECTED, "502 with the default (when not collected)")
    check(TC.SetSetting("otherItems", "always"), "the setting is taken")
    equal(shown(c, 502), table.concat({ "-: ", COLLECTED, "-: ", GOLD .. ":Other items using this appearance:",
        "FFFFFF:Felcloth Boots | " .. GREEN .. ":Collected" }, "\n"), "502 with Always")
    equal(shown(c, 501), table.concat({ "-: ", COLLECTED, "-: ", GOLD .. ":Other items using this appearance:",
        "FFFFFF:Plate Sabatons | FFFFFF:World Drop" }, "\n"), "501 with Always")
    tipNoErrors(c, "always")
end)

test("TC-15 a listed item's data is asked for once per item per session, not on every show", function()
    local c = tipFixture()
    local function asked(itemID)
        local n = 0
        for _, id in ipairs(c.loadRequests) do if id == itemID then n = n + 1 end end
        return n
    end
    for _ = 1, 5 do tipLines(c, 504) end
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    for _ = 1, 5 do tipLines(c, 504) end
    equal(asked(503), 1, "503's requests")
    equal(asked(505), 0, "505 is loaded: no request")
    check(shown(c, 504):find("\nFF2020:Retrieving item information | FFFFFF:World Drop", 1, true), "503 retrieving, in red")
    tipNoErrors(c, "requests")
end)

test("TC-15 for every fixture item the tooltip's collected answer is the browser's IsCollected", function()
    local c = tipFixture()
    SlashCmdList.TC("skipgreys")
    local n = 0
    for itemID = 501, 702 do
        local appearanceID = C_TransmogCollection.GetItemInfo(itemID)
        if appearanceID then
            local status = statusOf(c, itemID)
            local collected = status == COLLECTED
            check(collected or (status or ""):find("^" .. ORANGE .. ":Not collected"), itemID .. ": a status, got " .. tostring(status))
            equal(collected, TC.Appearances.IsCollected({ id = appearanceID }), itemID .. ": collected")
            n = n + 1
        end
    end
    equal(n, 17, "fixture items with an appearance")
    tipNoErrors(c, "same rule")
end)

test("TC-15 hovering one item for ten seconds computes once; the collection event and a setting change compute again", function()
    local c = tipFixture()
    -- a listed item of 504 (503) waits for its data, which arrives after 1 s
    tipLines(c, 504)
    c.advance(2)
    local before = c.transmogInfoCalls
    for _ = 1, 50 do tipLines(c, 504) c.advance(0.2) end
    equal(c.transmogInfoCalls - before, 1, "computations over 50 shows")
    c.collectedSources[22] = true
    equal(statusOf(c, 504), notCollected("World Drop"), "kept until the event")
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    equal(statusOf(c, 504), COLLECTED, "after the event")
    equal(c.transmogInfoCalls - before, 2, "computations after the event")
    TC.SetSetting("lowestPrice", false)
    tipLines(c, 504)
    equal(c.transmogInfoCalls - before, 3, "a setting change computes again")
    tipLines(c, 504)
    equal(c.transmogInfoCalls - before, 3, "and then keeps it")
    equal(statusOf(c, 505), COLLECTED, "505 shares the look")
    tipNoErrors(c, "memory")
end)

test("TC-15 an API call that raises adds no line, raises nothing and is reported once", function()
    local c = tipFixture()
    c.collectedRaises = true
    local ok, lines = pcall(tipLines, c, 504)
    check(ok, "the post-call raised: " .. tostring(lines))
    equal(#lines, 0, "lines when the call raises")
    equal(#tipLines(c, 505), 0, "lines on a second item")
    equal(#c.errors, 1, "errors reported: " .. table.concat(c.errors, "; "))
    c.collectedRaises = false
    equal(statusOf(c, 504), notCollected("World Drop"), "once the call answers again")
    sentNothing(c, "raises")
end)

-- The tooltip module's kept answers: the table `memo` its event handler
-- assigns (an upvalue of that handler), counted.
local function memoSize(c)
    for _, w in ipairs(c.widgets) do
        if w.events.TRANSMOG_COLLECTION_UPDATED and w.scripts.OnEvent then
            local i = 1
            while true do
                local name, value = debug.getupvalue(w.scripts.OnEvent, i)
                if not name then break end
                if name == "memo" then
                    local n = 0
                    for _ in pairs(value) do n = n + 1 end
                    return n
                end
                i = i + 1
            end
        end
    end
    error("the tooltip module's memo was not found")
end

test("TC-15 F1 the kept answers are bounded: 1,500 distinct links leave fewer than 1,000, and answers stay right", function()
    local c = tipFixture()
    for itemID = 2000, 3499 do tipLines(c, itemID) end
    local size = memoSize(c)
    check(size > 0 and size < 1000, "fewer than 1,000 kept answers, got " .. size)
    equal(statusOf(c, 501), COLLECTED, "501 after the reset")
    equal(statusOf(c, 502), COLLECTED, "502 after the reset")
    equal(statusOf(c, 504), notCollected("World Drop"), "504 after the reset")
    check(memoSize(c) < 1000, "still bounded")
    tipNoErrors(c, "bounded memory")
end)

test("TC-15 F2 collected is the shared rule's answer alone, even when the item's own source reads collected", function()
    local c = tipFixture()
    -- 504's own source (22) is collected, but the appearance's source list does not hold it
    c.collectedSources[22] = true
    local all = C_TransmogCollection.GetAllAppearanceSources
    C_TransmogCollection.GetAllAppearanceSources = function(id)
        local out = {}
        for _, s in ipairs(all(id) or {}) do if s ~= 22 then out[#out + 1] = s end end
        return out
    end
    equal(TC.Appearances.IsCollected({ id = 2 }), false, "the browser's rule: not collected")
    check(statusOf(c, 504):find("^" .. ORANGE .. ":Not collected"), "the tooltip says what the rule says")
    tipNoErrors(c, "own source only")
end)

test("TC-15 F3 with skip greys on, an item whose quality is unknown shows nothing until its data says it is green or better", function()
    local c = tipFixture()
    equal(TC.Config.skipPoorAndCommon, true, "skip on")
    equal(#tipLines(c, 711), 0, "white, data not loaded")
    equal(#tipLines(c, 712), 0, "green, data not loaded")
    c.advance(1.1)
    equal(#tipLines(c, 711), 0, "white, data in")
    equal(statusOf(c, 712), notCollected("World Drop"), "green, data in")
    tipNoErrors(c, "unknown quality")
end)

test("TC-15 F3 with skip greys off, an item whose quality is unknown still gets its line", function()
    local c = tipFixture()
    SlashCmdList.TC("skipgreys")
    equal(statusOf(c, 711), notCollected("World Drop"), "white, data not loaded, skip off")
    tipNoErrors(c, "unknown quality, skip off")
end)

test("TC-15 F4 the lines are added once per show, again after the tooltip starts over", function()
    local c = tipFixture()
    equal(#tipLines(c, 601), 8, "the first show")
    for _, post in ipairs(c.postCalls) do post.fn(GameTooltip, { type = post.dataType }) end
    for _, post in ipairs(c.postCalls) do post.fn(GameTooltip, { type = post.dataType }) end
    equal(#GameTooltip.lines, 8, "two more post-calls for the same show")
    equal(#tipLines(c, 601), 8, "shown again after SetOwner")
    equal(#tipLines(c, 502), 2, "another item")
    TC.SetSetting("tooltipStyle", "compact")
    c.tooltipPre = function(tip) tip:AddLine("Felcloth Boots", 1, 1, 1) end
    equal(shown(c, 501), "FFFFFF:Felcloth Boots | " .. COLLECTED, "Compact: the name line written")
    for _, post in ipairs(c.postCalls) do post.fn(GameTooltip, { type = post.dataType }) end
    equal(#GameTooltip.lines, 1, "Compact: a second post-call adds no fallback line")
    tipNoErrors(c, "once per show")
end)

test("TC-15 F5 a tooltip shown before the settings are loaded raises nothing; the settings then apply", function()
    local c = tipFixture({ unloaded = true })
    equal(TC.Config, nil, "no settings yet")
    equal(statusOf(c, 502), COLLECTED, "a line with no settings")
    equal(statusOf(c, 701), notCollected("World Drop"), "no skip without settings")
    c.fire("ADDON_LOADED", "TransmogChecker")
    equal(#tipLines(c, 701), 0, "grey skipped once the settings are in")
    tipNoErrors(c, "unloaded settings")
end)

test("TC-15 F5 TC.Appearances missing, or its OfItem: no line, nothing raised, the error reported once", function()
    for _, how in ipairs({ "Appearances", "OfItem" }) do
        local c = tipFixture()
        if how == "Appearances" then TC.Appearances = nil else TC.Appearances.OfItem = nil end
        for i = 1, 10 do
            local ok, lines = pcall(tipLines, c, i % 2 == 0 and 501 or 504)
            check(ok, how .. ": the post-call raised: " .. tostring(lines))
            equal(#lines, 0, how .. ": lines")
        end
        equal(#c.errors, 1, how .. ": errors reported: " .. table.concat(c.errors, "; "))
        equal(#c.misuse, 0, how .. ": misuse")
    end
end)

test("TC-15 F5 /tc debug prints once per computation, not per show", function()
    local c = tipFixture()
    SlashCmdList.TC("debug")
    local function computed()
        local n = 0
        for _, text in ipairs(c.printed) do if text:find("computed", 1, true) then n = n + 1 end end
        return n
    end
    for _ = 1, 6 do tipLines(c, 504) end
    equal(computed(), 1, "six shows of one item")
    for _ = 1, 6 do tipLines(c, 505) end
    equal(computed(), 2, "six shows of a second item")
    SlashCmdList.TC("debug")
    tipLines(c, 501)
    equal(computed(), 2, "debug off: silent")
    tipNoErrors(c, "debug")
end)

---------------------------------------------------------------- Item tooltip, slice D1: the page's five cases

-- item-tooltip v3's five items, feet in the fake: 1101 collected from
-- itself (a tailored source); 1201 collected through 1203, which the list
-- shows before 1202; 1301 not collected, binds when equipped; 1401 binds
-- when picked up, one boss drop; 1501 not collected with five other items.
-- Quality 2 is green (1EFF00). c.tooltipPre puts the game's name line first
-- (white), with c.nameRight on its right when set, and Blizzard's own
-- line after it when c.blizzardLine is set.
local function pageFixture(opts)
    local feet = Fake.CATEGORIES.Feet
    local function item(name, quality, bindType, subClassID)
        return { name = name, quality = quality, bindType = bindType, subType = "Boots", classID = 4,
            subClassID = subClassID or 1, equipLoc = "INVTYPE_FEET" }
    end
    local o = {
        appearances = {
            { id = 11, uiOrder = 5, category = feet, sources = { 111 }, sourceTypes = { 6 }, collectedSource = 111 },
            { id = 12, uiOrder = 4, category = feet, sources = { 121, 122, 123 }, collectedSource = 123 },
            { id = 13, uiOrder = 3, category = feet, sources = { 131 } },
            { id = 14, uiOrder = 2, category = feet, sources = { 141 }, sourceTypes = { 1 } },
            { id = 15, uiOrder = 1, category = feet, sources = { 151, 152, 153, 154, 155, 156 } },
        },
        sourceItems = { [111] = 1101, [121] = 1201, [122] = 1202, [123] = 1203, [131] = 1301, [141] = 1401,
            [151] = 1501, [152] = 1506, [153] = 1505, [154] = 1504, [155] = 1503, [156] = 1502 },
        items = {
            [1101] = item("Runecloth Boots", 2, 2), [1201] = item("Abjurer's Boots of the Owl", 2, 2),
            [1202] = item("Abjurer's Boots of Intellect", 2, 2), [1203] = item("Abjurer's Boots of Spirit", 2, 2),
            [1301] = item("Feline Mantle", 2, 2, 2), [1401] = item("Cape of the Brotherhood", 3, 1),
            [1501] = item("Ivycloth Boots of the Eagle", 2, 2), [1502] = item("Ivycloth Boots of Intellect", 2, 2),
            [1503] = item("Ivycloth Boots of the Owl", 2, 2), [1504] = item("Ivycloth Boots of Spirit", 2, 2),
            [1505] = item("Ivycloth Boots of Stamina", 2, 2), [1506] = item("Ivycloth Boots of the Whale", 2, 2),
        },
        drops = { [141] = { { encounter = "Edwin VanCleef", instance = "The Deadmines" } } },
    }
    for k, v in pairs(opts or {}) do o[k] = v end
    local items = o.items
    local c = boot(o)
    c.fire("ADDON_LOADED", "TransmogChecker")
    c.qualityColors = { [2] = { 30 / 255, 1, 0 }, [3] = { 0, 112 / 255, 221 / 255 } }
    TRANSMOGRIFY_TOOLTIP_APPEARANCE_UNKNOWN = "You haven't collected this appearance"
    c.tooltipPre = function(tip)
        local name = items[c.idOf(tip.item)].name
        if c.nameRight then tip:AddDoubleLine(name, c.nameRight, 1, 1, 1, 0.5, 0.5, 0.5) else tip:AddLine(name, 1, 1, 1) end
        if c.blizzardLine then tip:AddLine(TRANSMOGRIFY_TOOLTIP_APPEARANCE_UNKNOWN, 0.53, 0.67, 1) end
    end
    return c
end
-- The browser checks the appearance and finds the item at copper (a click
-- on its tile); the check ends within the 10 seconds advanced.
local function priced(c, appearanceID, itemID, copper)
    c.ah.listings = { listing(C_Item.GetItemInfo(itemID), itemID, copper) }
    TC.BrowserState.ClickTile({ id = appearanceID, slot = "feet", category = Fake.CATEGORIES.Feet })
    c.advance(10)
end
local function lines(list) return table.concat(list, "\n") end
local CASE3_FULL = { "FFFFFF:Feline Mantle", "-: ", ORANGE .. ":[bag]Not collected | FFFFFF:World Drop", WHITE .. ":" .. IN_BAGS }
local CASE5_HEAD = { "FFFFFF:Ivycloth Boots of the Eagle", "-: ", ORANGE .. ":[bag]Not collected | FFFFFF:World Drop", WHITE .. ":" .. IN_BAGS }
local CASE5_LIST = { "-: ", GOLD .. ":Other items using this appearance:", "1EFF00:Ivycloth Boots of Intellect | FFFFFF:World Drop",
    "1EFF00:Ivycloth Boots of the Owl | FFFFFF:World Drop", "1EFF00:Ivycloth Boots of Spirit | FFFFFF:World Drop", GREY .. ":and 2 more items" }
local function join(...)
    local out = {}
    for _, list in ipairs({ ... }) do for _, line in ipairs(list) do out[#out + 1] = line end end
    return lines(out)
end

test("D1 Full, the five cases without a price, line for line", function()
    local c = pageFixture()
    equal(shown(c, 1101, true), lines({ "FFFFFF:Runecloth Boots", "-: ", COLLECTED }), "1 collected from this item")
    equal(shown(c, 1201, true), lines({ "FFFFFF:Abjurer's Boots of the Owl", "-: ", COLLECTED }), "2 collected from another item")
    equal(shown(c, 1301, true), lines(CASE3_FULL), "3 not collected, binds when equipped, in the bags")
    equal(GameTooltip.lines[3].wrap, false, "3: the status does not wrap")
    equal(GameTooltip.lines[4].wrap, true, "3: the sentence wraps")
    equal(shown(c, 1401), lines({ "FFFFFF:Cape of the Brotherhood", "-: ",
        ORANGE .. ":Not collected | FFFFFF:Drop: Edwin VanCleef (The Deadmines)" }), "4 binds when picked up, a chat link")
    equal(shown(c, 1501, true), join(CASE5_HEAD, CASE5_LIST), "5 five other items")
    tipNoErrors(c, "full")
end)

-- i18n slice D: the client's texts follow the chosen language. A language
-- other than the client's (GetLocale, enGB as enUS) reads the locale
-- table's string; the client's own language reads the client's global.
test("i18n D tooltip: under a language other than the client's, Collected, the source names and the list's header are the chosen language's; in the client's own, the client's globals", function()
    local c = pageFixture({ locale = "enUS" })
    TC.SetLanguage("deDE")
    local text = shown(c, 1501, true)
    check(text:find("Nicht gesammelt | FFFFFF:Weltbeute", 1, true), "the source name in German:\n" .. text)
    check(text:find(":Andere Gegenstände mit dieser Vorlage:", 1, true), "the list's header in German:\n" .. text)
    check(text:find("Ivycloth Boots of Intellect | FFFFFF:Weltbeute", 1, true), "a row's source in German:\n" .. text)
    check(not text:find("World Drop", 1, true) and not text:find("Other items", 1, true), "no English left:\n" .. text)
    equal(shown(c, 1201, true), lines({ "FFFFFF:Abjurer's Boots of the Owl", "-: ", GREEN .. ":[check]Gesammelt" }), "Collected in German")
    tipNoErrors(c, "override")
    -- the client's own language, on auto or chosen, enGB as enUS: the globals as they are
    for _, case in ipairs({ { "enUS", "auto" }, { "enGB", "auto" }, { "enGB", "enUS" }, { "deDE", "deDE" } }) do
        local d = pageFixture({ locale = case[1] })
        TC.SetLanguage(case[2])
        TRANSMOG_COLLECTED, TRANSMOG_SOURCE_4, WARDROBE_OTHER_ITEMS = "client collected", "client world drop", "client header"
        local what = case[1] .. " client, " .. case[2]
        text = shown(d, 1501, true)
        check(text:find("| FFFFFF:client world drop", 1, true), what .. ": the client's source name:\n" .. text)
        check(text:find(":client header", 1, true), what .. ": the client's header:\n" .. text)
        equal(shown(d, 1201, true), lines({ "FFFFFF:Abjurer's Boots of the Owl", "-: ", GREEN .. ":[check]client collected" }), what .. ": the client's Collected")
        tipNoErrors(d, what)
    end
end)

test("D1 Full, cases 3 and 5 with the price the browser saw 3 min ago, line for line", function()
    local c = pageFixture()
    priced(c, 13, 1301, 7450)
    priced(c, 15, 1501, 4150)
    local touches = #c.auctionTouches
    c.advance(180)
    equal(shown(c, 1301, true), join(CASE3_FULL, { GOLD .. ":Lowest price |cFF8080803 min ago|r | FFFFFF:74s 50c" }), "3 with a price")
    equal(shown(c, 1501, true), join(CASE5_HEAD, { GOLD .. ":Lowest price |cFF8080803 min ago|r | FFFFFF:41s 50c" }, CASE5_LIST),
        "5 with a price")
    equal(#c.auctionTouches, touches, "the tooltip touched no auction house call")
    noErrors(c, "full with a price")
end)

test("D1 Compact, the five cases, line for line: the status on the name line, one line only for the bags' sentence", function()
    local c = pageFixture()
    TC.SetSetting("tooltipStyle", "compact")
    priced(c, 13, 1301, 7450)
    equal(shown(c, 1101, true), "FFFFFF:Runecloth Boots | " .. COLLECTED, "1")
    equal(shown(c, 1201, true), "FFFFFF:Abjurer's Boots of the Owl | " .. COLLECTED, "2")
    equal(shown(c, 1301, true), lines({ "FFFFFF:Feline Mantle | " .. ORANGE .. ":Not collected", WHITE .. ":[bag]" .. IN_BAGS }),
        "3: no price in Compact")
    equal(GameTooltip.lines[2].wrap, true, "3: the sentence wraps")
    equal(shown(c, 1401), "FFFFFF:Cape of the Brotherhood | " .. ORANGE .. ":Not collected", "4")
    equal(shown(c, 1501, true), lines({ "FFFFFF:Ivycloth Boots of the Eagle | " .. ORANGE .. ":Not collected |cFF808080+5 items|r",
        WHITE .. ":[bag]" .. IN_BAGS }), "5")
    noErrors(c, "compact")
end)

test("D1 Compact's fallback: the name line's right side taken, writing it failing, or no such region: the status as a line", function()
    local c = pageFixture()
    TC.SetSetting("tooltipStyle", "compact")
    c.nameRight = "Item Level 22"
    equal(shown(c, 1501, true), lines({ "FFFFFF:Ivycloth Boots of the Eagle | 808080:Item Level 22",
        ORANGE .. ":Not collected |cFF808080+5 items|r", WHITE .. ":[bag]" .. IN_BAGS }), "5, taken: the other addon's text kept")
    c.nameRight = nil
    c.rightWriteFails = true
    equal(shown(c, 1101, true), lines({ "FFFFFF:Runecloth Boots", COLLECTED }), "1, the write does not hold")
    check(not GameTooltip.lines[1].rightShown, "1: the right side left hidden")
    c.rightWriteFails = false
    c.noRightRegions = true
    equal(shown(c, 1401), lines({ "FFFFFF:Cape of the Brotherhood", ORANGE .. ":Not collected" }), "4, no right region")
    tipNoErrors(c, "fallback")
end)

-- fix D F2: the design's fourth case is a chat link, the window it opens ItemRefTooltip.
test("D1 a chat link: ItemRefTooltip gets GameTooltip's lines in Full; in Compact the fallback line, its name line untouched", function()
    local c = pageFixture()
    priced(c, 13, 1301, 7450)
    local ref = c.newTooltip("ItemRefTooltip")
    for _, itemID in ipairs({ 1101, 1201, 1301, 1401, 1501 }) do
        local expected = shown(c, itemID)
        check(expected:find("\n", 1, true), itemID .. ": GameTooltip has our lines")
        equal(shown(c, itemID, nil, ref), expected, itemID .. ", Full: the same lines")
    end
    TC.SetSetting("tooltipStyle", "compact")
    equal(shown(c, 1401), "FFFFFF:Cape of the Brotherhood | " .. ORANGE .. ":Not collected", "GameTooltip: on the name line")
    equal(shown(c, 1401, nil, ref), lines({ "FFFFFF:Cape of the Brotherhood", ORANGE .. ":Not collected" }), "4, Compact: the fallback")
    equal(shown(c, 1101, nil, ref), lines({ "FFFFFF:Runecloth Boots", COLLECTED }), "1, Compact: the fallback")
    check(not ref.lines[1].rightShown and ref.lines[1].right == nil, "the name line's right side not written")
    noErrors(c, "chat link")
    equal(#c.ah.sends, 1, "only the check that found the price was read")
end)

-- fix D F3: SetBagItem shows bank slots too (Camelot/BankFrame.lua:329-338);
-- only a carried bag (the backpack 0 through NUM_TOTAL_EQUIPPED_BAG_SLOTS,
-- Constants.lua:165-170) is "In your bags".
test("D1 In your bags: only for a carried bag; a bank bag or an unknown bag index falls through to the next rule", function()
    local c = pageFixture()
    local elsewhere = shown(c, 1301)
    check(not elsewhere:find(IN_BAGS, 1, true), "a chat or merchant item: not in the bags")
    for _, bag in ipairs({ 0, 1, 4, 5 }) do
        equal(shown(c, 1301, bag), lines(CASE3_FULL), "carried bag " .. bag)
    end
    for _, bag in ipairs({ -3, -2, -1, 6, 14, 15, "unknown" }) do
        equal(shown(c, 1301, bag), elsewhere, "bag " .. tostring(bag) .. ": the next rule")
    end
    TC.BrowserState.SetBags({ [13] = true })
    equal(shown(c, 1301, 6), lines(CASE3_FULL), "a bank item whose appearance the browser's bag read found: in the bags")
    TC.BrowserState.SetBags({})
    tipNoErrors(c, "bag index")
end)

test("D1 the other items' cap: 1, 3 and 4 listed in full, 9 as 3 and and 6 more items; the item never lists itself", function()
    for _, n in ipairs({ 1, 3, 4, 9 }) do
        local sources, sourceItems, items = { 200, 199 }, { [200] = 2000, [199] = 2000 }, { [2000] = { name = "Own Boots",
            quality = 2, bindType = 1, subType = "Boots", classID = 4, subClassID = 1, equipLoc = "INVTYPE_FEET" } }
        for i = 1, n do
            sources[#sources + 1], sourceItems[200 + i] = 200 + i, 2000 + i
            items[2000 + i] = { name = "Boots " .. i, quality = 2, bindType = 1, subType = "Boots", classID = 4, subClassID = 1 }
        end
        local c = boot({ appearances = { { id = 20, uiOrder = 1, category = Fake.CATEGORIES.Feet, sources = sources } },
            sourceItems = sourceItems, items = items })
        c.fire("ADDON_LOADED", "TransmogChecker")
        local text = shown(c, 2000)
        local rows, more = 0, nil
        for _, line in ipairs(GameTooltip.lines) do
            if line.text:find("^Boots %d") then rows = rows + 1 end
            if line.text:find("more items", 1, true) then more = line.text end
            check(not line.text:find("Own Boots", 1, true), n .. ": the item lists itself\n" .. text)
        end
        equal(rows, n <= 4 and n or 3, n .. " other items: rows")
        equal(more, n > 4 and ("and " .. (n - 3) .. " more items") or nil, n .. " other items: and N more")
        equal(#GameTooltip.lines, 4 + rows + (more and 1 or 0), n .. ": lines")
        noErrors(c, n .. " others")
    end
end)

test("D1 the price line: just now, then its age; absent without a price, with the setting off, for a collected look", function()
    local c = pageFixture()
    check(not shown(c, 1301, true):find("Lowest price", 1, true), "no price before the browser saw one")
    priced(c, 13, 1301, 7450)
    check(shown(c, 1301, true):find("\n" .. GOLD .. ":Lowest price |cFF808080just now|r | FFFFFF:74s 50c", 1, true), "just now")
    c.advance(130)
    check(shown(c, 1301, true):find("Lowest price |cFF8080802 min ago|r", 1, true), "the age moves on while kept: 2 min")
    check(TC.SetSetting("lowestPrice", false), "the setting is taken")
    check(not shown(c, 1301, true):find("Lowest price", 1, true), "setting off")
    TC.SetSetting("lowestPrice", true)
    priced(c, 11, 1101, 900)
    check(not shown(c, 1101, true):find("Lowest price", 1, true), "a collected look shows no price")
    noErrors(c, "price line")
end)

test("D1 the session price survives the auction window closing and reopening, reads no auction house, follows the latest check", function()
    local c = pageFixture()
    priced(c, 13, 1301, 7450)
    TC.BrowserState.Leave()
    TC.BrowserState.Reset()
    local touches, sends = #c.auctionTouches, #c.ah.sends
    check(shown(c, 1301, true):find("FFFFFF:74s 50c", 1, true), "kept after the visit ended")
    TC.BrowserState.Enter()
    TC.BrowserState.Reset()
    check(shown(c, 1301, true):find("FFFFFF:74s 50c", 1, true), "kept on the next visit")
    equal(#c.auctionTouches .. "/" .. #c.ah.sends, touches .. "/" .. sends, "hovers read no auction house")
    equal(select(1, TC.BrowserState.SessionPrice(13)), 7450, "the state's one function")
    -- a later check that finds nothing for sale: no price
    c.ah.listings = {}
    TC.BrowserState.ClickTile({ id = 13, slot = "feet", category = Fake.CATEGORIES.Feet })
    c.advance(10)
    check(not shown(c, 1301, true):find("Lowest price", 1, true), "not for sale now: no price line")
    noErrors(c, "session price")
end)

test("D1 the session price from a scan of the slot", function()
    local c = pageFixture()
    c.ah.listings = { listing("Feline Mantle", 1301, 7450), listing("Ivycloth Boots of Spirit", 1504, 4150) }
    TC.BrowserState.SelectSlot("feet")
    TC.BrowserState.ScanAgain()
    c.advance(10)
    equal(select(1, TC.BrowserState.SessionPrice(13)), 7450, "the scan's lowest price kept")
    check(shown(c, 1501, true):find("Lowest price |cFF808080just now|r | FFFFFF:41s 50c", 1, true), "on the tooltip of an item of the look")
    -- the next scan of the slot finds 13 no longer: its price goes
    c.ah.listings = { listing("Ivycloth Boots of Spirit", 1504, 4150) }
    TC.BrowserState.ScanAgain()
    c.advance(10)
    equal(TC.BrowserState.SessionPrice(13), nil, "gone with the next scan")
    noErrors(c, "scan price")
end)

test("D1 pending: in the bags from the tooltip or the bag read, bought from a purchase; a chat link not pending has the bind sentence", function()
    local c = pageFixture()
    equal(shown(c, 1301), lines({ "FFFFFF:Feline Mantle", "-: ", notCollected("World Drop"), WHITE .. ":" .. BIND_SENTENCE }),
        "a chat link, nothing pending")
    TC.BrowserState.SetBags({ [13] = true })
    equal(shown(c, 1301), lines(CASE3_FULL), "the browser's bag read says in the bags")
    TC.BrowserState.SetBags({})
    TC.BrowserState.BuyFinished("completed", { appearance = { id = 13 } })
    equal(shown(c, 1301), lines({ "FFFFFF:Feline Mantle", "-: ", ORANGE .. ":[bag]Not collected | FFFFFF:World Drop",
        WHITE .. ":" .. BOUGHT_TEXT }), "bought")
    TC.SetSetting("tooltipStyle", "compact")
    equal(shown(c, 1301), lines({ "FFFFFF:Feline Mantle | " .. ORANGE .. ":Not collected", WHITE .. ":[bag]" .. BOUGHT_TEXT }),
        "bought, Compact")
    equal(shown(c, 1301, true), lines({ "FFFFFF:Feline Mantle | " .. ORANGE .. ":Not collected", WHITE .. ":[bag]" .. IN_BAGS }),
        "in the bags comes first")
    tipNoErrors(c, "pending")
end)

test("D1 the Not collected colour: orange by default, light blue and white as presets, in both styles; nothing else changes", function()
    local c = pageFixture()
    for _, case in ipairs({ { "orange", "FF7F00" }, { "lightBlue", "87ABFF" }, { "white", "FFFFFF" } }) do
        check(TC.SetSetting("notCollectedColor", case[1]), case[1] .. " taken")
        TC.SetSetting("tooltipStyle", "full")
        equal(shown(c, 1301, true), lines({ "FFFFFF:Feline Mantle", "-: ", case[2] .. ":[bag]Not collected | FFFFFF:World Drop",
            WHITE .. ":" .. IN_BAGS }), case[1] .. ", Full")
        TC.SetSetting("tooltipStyle", "compact")
        equal(shown(c, 1501), "FFFFFF:Ivycloth Boots of the Eagle | " .. case[2] .. ":Not collected |cFF808080+5 items|r", case[1] .. ", Compact")
    end
    equal(TC.SetSetting("notCollectedColor", "red"), false, "a colour that is no preset is refused")
    equal(TC.Config.notCollectedColor, "white", "and changes nothing")
    tipNoErrors(c, "colours")
end)

test("D1 other items Off: no list in Full, no count in Compact", function()
    local c = pageFixture()
    TC.SetSetting("otherItems", "off")
    equal(shown(c, 1501, true), lines(CASE5_HEAD), "Full")
    TC.SetSetting("tooltipStyle", "compact")
    equal(shown(c, 1501, true), lines({ "FFFFFF:Ivycloth Boots of the Eagle | " .. ORANGE .. ":Not collected", WHITE .. ":[bag]" .. IN_BAGS }),
        "Compact")
    TC.SetSetting("otherItems", "always")
    equal(shown(c, 1201), "FFFFFF:Abjurer's Boots of the Owl | " .. COLLECTED, "Compact, collected: the check alone")
    noErrors(c, "others off")
end)

test("D1 Show on item tooltips off: no line and no name line write; Blizzard's line left alone", function()
    local c = pageFixture()
    c.blizzardLine = true
    check(TC.SetSetting("tooltipShow", false), "taken")
    equal(shown(c, 1501, true), "FFFFFF:Ivycloth Boots of the Eagle\n87ABFF:You haven't collected this appearance", "Full off")
    TC.SetSetting("tooltipStyle", "compact")
    equal(shown(c, 1501, true), "FFFFFF:Ivycloth Boots of the Eagle\n87ABFF:You haven't collected this appearance", "Compact off")
    TC.SetSetting("tooltipShow", true)
    check(shown(c, 1501, true):find("Not collected", 1, true), "on again at once")
    tipNoErrors(c, "show off")
end)

test("D1 Blizzard's own line is hidden whenever ours show, in both styles; left alone for a grey item skipped or no appearance", function()
    local c = pageFixture()
    c.blizzardLine = true
    shown(c, 1501, true)
    check(GameTooltip.lines[2].hidden and GameTooltip.lines[2].text == "", "Full: hidden")
    TC.SetSetting("tooltipStyle", "compact")
    shown(c, 1301, true)
    check(GameTooltip.lines[2].hidden and GameTooltip.lines[2].text == "", "Compact: hidden")
    TRANSMOGRIFY_TOOLTIP_APPEARANCE_UNKNOWN = nil
    local d = tipFixture()
    TRANSMOGRIFY_TOOLTIP_APPEARANCE_UNKNOWN = "You haven't collected this appearance"
    d.tooltipPre = function(tip)
        tip:AddLine("Shoes")
        tip:AddLine(TRANSMOGRIFY_TOOLTIP_APPEARANCE_UNKNOWN)
    end
    for _, itemID in ipairs({ 701, 950 }) do
        equal(lines(tipLines(d, itemID)), "Shoes\nYou haven't collected this appearance", itemID .. ": untouched")
        for _, line in ipairs(GameTooltip.lines) do check(not line.hidden, itemID .. ": no line hidden") end
    end
    TRANSMOGRIFY_TOOLTIP_APPEARANCE_UNKNOWN = nil
    tipNoErrors(d, "blizzard line")
end)

---------------------------------------------------------------- Slice D1: the tooltip's settings and the slash commands

local TOOLTIP_KEYS = { "tooltipShow", "tooltipStyle", "notCollectedColor", "otherItems", "lowestPrice", "skipPoorAndCommon", "debug" }
local function tooltipSettings()
    local out = {}
    for i, k in ipairs(TOOLTIP_KEYS) do out[i] = tostring(TransmogCheckerDB[k]) end
    return table.concat(out, "/")
end

test("D1 settings: the defaults on a first run; Blizzard's line is no setting", function()
    local c = boot({ saved = false })
    c.fire("ADDON_LOADED", "TransmogChecker")
    equal(tooltipSettings(), "true/full/orange/notCollected/true/true/false", "the defaults")
    equal(TransmogCheckerDB.filterBlizzNotCollectedLine, nil, "no Blizzard line setting written")
    equal(TransmogCheckerDB.hideCollectedAlts, nil, "no old alts setting written")
    noErrors(c, "defaults")
end)

test("D1 settings: malformed values load as the defaults; an existing user's values carry over, the old fields left on disk", function()
    local c = boot({ saved = false })
    TransmogCheckerDB = { tooltipShow = "yes", tooltipStyle = "big", notCollectedColor = 5, otherItems = {}, lowestPrice = 1,
        skipPoorAndCommon = "no", debug = "x" }
    c.fire("ADDON_LOADED", "TransmogChecker")
    equal(tooltipSettings(), "true/full/orange/notCollected/true/true/false", "malformed")
    for _, case in ipairs({ { false, "always" }, { true, "notCollected" } }) do
        local d = boot({ saved = false })
        TransmogCheckerDB = { hideCollectedAlts = case[1], filterBlizzNotCollectedLine = false, skipPoorAndCommon = false, debug = true }
        d.fire("ADDON_LOADED", "TransmogChecker")
        equal(tooltipSettings(), "true/full/orange/" .. case[2] .. "/true/false/true", tostring(case[1]) .. ": carried over")
        equal(tostring(TransmogCheckerDB.hideCollectedAlts) .. "/" .. tostring(TransmogCheckerDB.filterBlizzNotCollectedLine),
            tostring(case[1]) .. "/false", "the old fields left alone")
        noErrors(d, "carried over")
    end
    noErrors(c, "malformed")
end)

test("D1 settings: TC.SetSetting stores a valid value and answers true, refuses anything else; TC.Setting reads", function()
    local c = boot({ saved = false })
    equal(TC.SetSetting("tooltipStyle", "compact"), false, "before the saved table is loaded")
    c.fire("ADDON_LOADED", "TransmogChecker")
    for _, case in ipairs({ { "tooltipShow", false }, { "tooltipStyle", "compact" }, { "notCollectedColor", "lightBlue" },
        { "otherItems", "off" }, { "lowestPrice", false }, { "skipPoorAndCommon", false } }) do
        equal(TC.SetSetting(case[1], case[2]), true, case[1])
        equal(TransmogCheckerDB[case[1]], case[2], case[1] .. " stored")
        equal(TC.Setting(case[1]), case[2], case[1] .. " read")
    end
    equal(TC.SetSetting("tooltipStyle", "huge"), false, "a bad value")
    equal(TC.SetSetting("lowestPrice", "no"), false, "a bad boolean")
    equal(TC.SetSetting("filterBlizzNotCollectedLine", true), false, "no longer a setting")
    equal(TC.SetSetting("nonsense", 1), false, "an unknown key")
    equal(TransmogCheckerDB.tooltipStyle, "compact", "unchanged by the refusals")
    noErrors(c, "set setting")
end)

test("D1 slash: /tc alts and /tc skipgreys flip their setting and print it; /tc blizz says the line is always hidden; help", function()
    local c = boot({ saved = false })
    c.fire("ADDON_LOADED", "TransmogChecker")
    local function said(msg)
        local from = #c.printed
        SlashCmdList.TC(msg)
        local out = {}
        for i = from + 1, #c.printed do out[#out + 1] = plain(c.printed[i]) end
        return table.concat(out, "\n")
    end
    equal(said("alts"), "TC: Other items with this look: always", "alts")
    equal(TransmogCheckerDB.otherItems, "always", "alts flipped")
    equal(said("alts"), "TC: Other items with this look: only when not collected", "alts back")
    TC.SetSetting("otherItems", "off")
    said("alts")
    equal(TransmogCheckerDB.otherItems, "always", "from off")
    equal(said("skipgreys"), "TC: Include grey & white items: on", "skipgreys")
    equal(TransmogCheckerDB.skipPoorAndCommon, false, "skipgreys flipped")
    equal(said("skipgreys"), "TC: Include grey & white items: off", "skipgreys back")
    local before = tooltipSettings()
    equal(said("blizz"), "TC: Blizzard's \"not collected\" line is now always hidden while TransmogChecker's lines show.", "blizz")
    equal(tooltipSettings(), before, "blizz changes nothing")
    equal(said("debug"), "TC: Debug mode enabled", "debug")
    equal(said("debug"), "TC: Debug mode disabled", "debug off")
    local help = "TC: /tc lists these commands.\nTC: /tc help lists these commands.\nTC: /tc look <item link or id> shows the item's look on the Appearances tab of the open auction house.\nTC: /tc debug turns debug output on or off."
    equal(said("help"), help, "help")
    equal(said(""), help, "/tc alone prints the help")
    equal(said("whatever"), help, "an unknown word prints the help")
    noErrors(c, "slash")
end)
end

---------------------------------------------------------------- Slice B: one view, filters, sort, Scan when shown, saved choices

-- Six Head appearances, 1001 collected, in the game's order 1001 to 1006,
-- each with three items whose sources are of these types: 1001 boss drops,
-- 1002 quests, 1003 professions, 1004 a boss drop, a quest and a world
-- drop, 1005 a type the client does not name (9), 1006 vendors. prices:
-- one listing per appearance id of its first item, put up for the scan and
-- the checks. saved: the saved browser table (default: none but Scan when
-- shown off, so nothing is read unless the test says, and since slice C
-- the sort Collections order, the start these tests were written for).
local SB_TYPES = { [1001] = { 1, 1, 1 }, [1002] = { 2, 2, 2 }, [1003] = { 6, 6, 6 }, [1004] = { 1, 2, 4 },
    [1005] = { 9, 9, 9 }, [1006] = { 3, 3, 3 } }
local SB_PRICES = { [1001] = 50, [1002] = 300, [1004] = 100, [1005] = 300 }
local function sbState(prices, opts)
    opts = opts or {}
    local list = Fake.appearances(6, 1)
    for _, a in ipairs(list) do a.sourceTypes = SB_TYPES[a.id] end
    opts.appearances = opts.appearances or list
    -- slice G: Show All set, as these tests were written on that default
    if opts.saved == nil then opts.saved = { scanWhenShown = false, show = "All", sort = "default" } end
    local c = bootState(opts)
    TC.BrowserState.Refresh()
    for id, price in pairs(prices or {}) do
        c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, price)
    end
    table.sort(c.ah.listings, function(a, b) return a.minPrice < b.minPrice end)
    return c
end
local function scanned(c)
    TC.BrowserState.ScanAgain()
    c.advance(10)
end
-- Unticks every Source entry but those named (keys: source types or "other").
local function onlySources(keep)
    local S = TC.BrowserState
    for _, e in ipairs(S.View().sources) do S.SetSource(e.value, keep[e.value] == true) end
end

test("slice B order: the one view lists the slot in the game's order, Default sort, Show All, For sale only off", function()
    local c = sbState(nil, { saved = { show = "All" } })
    local v = TC.BrowserState.View()
    equal(tileIDs(v), "1001,1002,1003,1004,1005,1006", "the game's order")
    equal(v.filter .. "/" .. tostring(v.forSaleOnly), "All/false", "Show All, For sale only off")
    equal(v.mode, nil, "no mode")
    equal(v.count, "6 appearances", "the count with no price known")
    noErrors(c, "order")
end)

test("slice B For sale only from a scan: the appearances with a known price, in the sort's order; the count", function()
    local c = sbState(SB_PRICES)
    scanned(c)
    TC.BrowserState.SetForSaleOnly(true)
    local v = TC.BrowserState.View()
    equal(tileIDs(v), "1001,1002,1004,1005", "priced, in the game's order")
    equal(v.count, "4 appearances, 4 for sale", "count")
    TC.BrowserState.SetForSaleOnly(false)
    equal(TC.BrowserState.View().count, "6 appearances, 4 for sale", "count with For sale only off")
    equal(#c.ah.sends, 1, "the scan only")
end)

test("slice B For sale only from a single tile check of this visit; a not-for-sale check does not pass", function()
    local c = sbState({ [1003] = 700 })
    TC.BrowserState.ClickTile(tileOf(1003).appearance)
    TC.BrowserState.ClickTile(tileOf(1006).appearance)
    c.advance(20)
    equal(TC.BrowserState.View().count, "6 appearances, 1 for sale", "count after the checks")
    TC.BrowserState.SetForSaleOnly(true)
    local v = TC.BrowserState.View()
    equal(tileIDs(v), "1003", "the checked appearance for sale only")
    equal(v.tiles[1].price, "7s", "its price")
    equal(v.empty, nil, "no empty state")
end)

test("slice B For sale only with no scan says to scan the slot; the button scans; tiles arrive as prices do", function()
    local c = sbState(SB_PRICES)
    c.ah.pageSize = 1
    TC.BrowserState.SetForSaleOnly(true)
    local v = TC.BrowserState.View()
    equal(#v.tiles, 0, "no tiles")
    equal(v.empty and v.empty.title, "Not scanned yet", "the empty state's title")
    equal(v.empty.text, "Scan the Head slot to see which appearances are for sale.", "its text")
    equal(v.empty.button, "Scan slot", "its button")
    equal(#c.ah.sends, 0, "nothing read by the filter")
    v.empty.action()
    equal(#c.ah.sends, 1, "the button scans")
    c.advance(0.26)
    v = TC.BrowserState.View()
    equal(tileIDs(v):sub(1, 16), "1001,placeholder", "the first price's tile, then placeholders")
    equal(v.empty, nil, "no empty state while it runs")
    c.advance(30)
    equal(tileIDs(TC.BrowserState.View()), "1001,1002,1004,1005", "every priced tile after the scan")
end)

test("slice B Source: one type, several, Other, an appearance of two types, and All sources", function()
    -- slice C: the saved start with the default sort, so All sources is the start
    local c = sbState(nil, { saved = { scanWhenShown = false, show = "All" } })
    local S = TC.BrowserState
    local names = {}
    for i, e in ipairs(S.View().sources) do names[i] = e.name .. (e.selected and "*" or "") end
    equal(table.concat(names, "|"), "Boss Drop*|Quest*|Vendor*|World Drop*|Achievement*|Profession*|Other*",
        "the client's source types, then Other, all ticked")
    onlySources({ [2] = true })
    equal(tileIDs(S.View()), "1002,1004", "Quest: the quest appearance and the one with a quest among its items")
    onlySources({ [2] = true, [6] = true })
    equal(tileIDs(S.View()), "1002,1003,1004", "Quest and Profession")
    onlySources({ other = true })
    equal(tileIDs(S.View()), "1005", "Other: the type the client does not name")
    onlySources({ [4] = true })
    equal(tileIDs(S.View()), "1004", "World Drop: the appearance of several types passes by any")
    onlySources({ [5] = true })
    local v = S.View()
    equal(v.empty and v.empty.title .. "/" .. v.empty.button, "No matches/All sources", "nothing from Achievement")
    v.empty.action()
    equal(tileIDs(S.View()), "1001,1002,1003,1004,1005,1006", "All sources ticks every entry")
    -- slice G: Show back on its default, Not collected, for the mark
    S.SetFilter("notCollected")
    equal(S.View().filtersChanged, false, "and is the start again")
    sentNothing(c, "source")
end)

test("slice B Source: all ticked reads no source; narrowed, each appearance is read once however often it is drawn", function()
    local c = sbState(SB_PRICES)
    local S = TC.BrowserState
    local base = c.sourcesCalls or 0
    for _ = 1, 5 do S.View() end
    S.SetSearch("item")
    S.SetFilter("notCollected")
    S.SetForSaleOnly(true)
    S.SetForSaleOnly(false)
    S.SetFilter("all")
    S.SetSearch("")
    equal((c.sourcesCalls or 0) - base, 0, "GetAppearanceSources calls with every entry ticked")
    S.SetSource(1, false)
    S.View()
    local first = (c.sourcesCalls or 0) - base
    equal(first, 6, "unticking Boss Drop reads each of the six once")
    for _ = 1, 10 do S.View() end
    for _, text in ipairs({ "i", "it", "ite", "item", "item 1", "" }) do S.SetSearch(text) end
    S.SetFilter("collected")
    S.SetFilter("all")
    S.SetSort("priceHigh")
    S.NextPage()
    S.SetSource(2, false)
    S.SetSource(1, true)
    equal((c.sourcesCalls or 0) - base, first, "no further call: redraws, typing, other choices, other entries")
    equal(#c.loadRequests, 0, "item data asked for by the filter: none (the search asks for names on its own)")
    sentNothing(c, "source reads")
end)

-- fix B, F4 (QA-B experiment E11): sourceType is Nilable before the item's
-- data is in (AppearanceSourceDocumentation.lua:21)
test("slice B Source: a type read before its item data is not remembered as Other; read again, then once", function()
    local c = sbState()
    local S = TC.BrowserState
    local real = C_TransmogCollection.GetAppearanceSources
    local unloaded = { [1002] = true, [1004] = 2 }
    C_TransmogCollection.GetAppearanceSources = function(id, ...)
        local r = real(id, ...)
        for i, s in ipairs(r or {}) do
            if unloaded[id] == true or unloaded[id] == i then s.sourceType = nil end
        end
        return r
    end
    onlySources({ [2] = true })
    local v = S.View()
    equal(tileIDs(v), "", "no Quest appearance known yet: 1002's types all nil, 1004's quest one nil")
    unloaded = {}
    c.fire("TRANSMOG_COLLECTION_UPDATED")
    S.Refresh()
    equal(tileIDs(S.View()), "1002,1004", "the next refresh reads them again and finds the quests")
    local base = c.sourcesCalls or 0
    for _ = 1, 5 do S.View() end
    S.SetSearch("item")
    S.SetSearch("")
    S.SetSource(6, true)
    equal((c.sourcesCalls or 0) - base, 0, "known types are read once per visit")
    C_TransmogCollection.GetAppearanceSources = real
    sentNothing(c, "unloaded source types")
end)

test("slice B Source: the client's count and validity of source types, its strings, the English fallbacks", function()
    local c = sbState()
    local names = {}
    TRANSMOG_SOURCE_1, TRANSMOG_SOURCE_7 = nil, "Trading Post"
    C_TransmogCollection.GetNumTransmogSources = function() return 7 end
    C_TransmogCollection.IsValidTransmogSource = function(n) return n ~= 5 end
    for i, e in ipairs(TC.BrowserState.View().sources) do names[i] = e.name end
    equal(table.concat(names, "|"), "Boss Drop|Quest|Vendor|World Drop|Profession|Trading Post|Other",
        "seven types less the invalid fifth, the English Boss Drop, Trading Post, Other")
    TRANSMOG_SOURCE_7 = nil
    noErrors(c, "source names")
end)

test("slice B sort: by price low and high, equal prices in the game's order, unpriced after in the game's order", function()
    local c = sbState(SB_PRICES)
    scanned(c)
    local S = TC.BrowserState
    S.SetSort("priceLow")
    equal(tileIDs(S.View()), "1001,1004,1002,1005,1003,1006", "low to high")
    S.SetSort("priceHigh")
    equal(tileIDs(S.View()), "1002,1005,1004,1001,1003,1006", "high to low")
    S.SetSort("default")
    equal(tileIDs(S.View()), "1001,1002,1003,1004,1005,1006", "Default: the game's order")
    S.SetSort("cheapest")
    equal(tileIDs(S.View()), "1001,1002,1003,1004,1005,1006", "an unknown sort changes nothing")
    local marked
    for _, e in ipairs(S.View().sorts) do if e.selected then marked = e.name end end
    equal(marked, "Collections order", "Collections order marked")
    equal(#c.ah.sends, 1, "the scan only")
end)

-- fix B, F3: a game's order unlike id order, so a tie broken by id shows
test("slice B sort: equal prices keep the game's order where it differs from id order, under both price sorts", function()
    local list = Fake.appearances(6, 1)
    for _, a in ipairs(list) do
        a.sourceTypes = SB_TYPES[a.id]
        -- 1005 (300) first of the not collected in the game's order, before 1002 (300)
        if a.id == 1005 then a.minIlvl = 0 end
    end
    local c = sbState(SB_PRICES, { appearances = list })
    scanned(c)
    local S = TC.BrowserState
    equal(tileIDs(S.View()), "1001,1005,1002,1003,1004,1006", "the game's order: the collected 1001, then 1005")
    S.SetSort("priceLow")
    equal(tileIDs(S.View()), "1001,1004,1005,1002,1003,1006", "low to high: 1005 before 1002 at 3s")
    S.SetSort("priceHigh")
    equal(tileIDs(S.View()), "1005,1002,1004,1001,1003,1006", "high to low: 1005 before 1002 at 3s")
    equal(#c.ah.sends, 1, "the scan only")
end)

test("slice B the sweep's look: not collected, for sale, cheapest first is first under its filters and sort", function()
    local c = sbState(SB_PRICES)
    scanned(c)
    local S = TC.BrowserState
    S.SetFilter("notCollected")
    S.SetForSaleOnly(true)
    S.SetSort("priceLow")
    local v = S.View()
    equal(tileIDs(v), "1004,1002,1005", "the cheapest look not collected first; the collected 1001 out")
    equal(v.tiles[1].price, "1s", "its price")
    equal(v.count, "3 appearances, 3 for sale", "count")
end)

test("slice B filters combine: Source with For sale only, Show with Source, class with For sale only", function()
    local c = sbState(SB_PRICES)
    scanned(c)
    local S = TC.BrowserState
    onlySources({ [2] = true })
    S.SetForSaleOnly(true)
    equal(tileIDs(S.View()), "1002,1004", "Quest and for sale")
    onlySources({ [1] = true })
    equal(tileIDs(S.View()), "1001,1004", "Boss Drop and for sale")
    S.SetFilter("notCollected")
    equal(tileIDs(S.View()), "1004", "Boss Drop, for sale and not collected")
    S.SetFilter("collected")
    S.SetForSaleOnly(false)
    equal(tileIDs(S.View()), "1001", "Boss Drop and collected")
    S.ResetFilters()
    S.SetForSaleOnly(true)
    S.SetSearch("Item 1005")
    equal(tileIDs(S.View()), "1005", "search and for sale")
    equal(#c.ah.sends, 1, "the scan only")
end)

test("slice B Reset filters: Show, For sale only, Source, class, weapon type, search and the sort back to their defaults", function()
    local c = slotState({ saved = { scanWhenShown = false } })
    local S = state()
    S.SelectSlot("mainhand")
    c.advance(1)
    local daggers
    for _, e in ipairs(S.View().weaponTypes.entries) do if e.name == "Daggers" then daggers = e.value end end
    S.SetFilter("collected")
    S.SetForSaleOnly(true)
    S.SetSource(1, false)
    S.SelectClass(8)
    S.SelectWeaponType(daggers)
    S.SetSearch("x")
    S.SetSort("priceHigh")
    equal(S.View().filtersChanged, true, "changed")
    S.ResetFilters()
    local v = S.View()
    local sort
    for _, e in ipairs(v.sorts) do if e.selected then sort = e.name end end
    local ticked = 0
    for _, e in ipairs(v.sources) do if e.selected then ticked = ticked + 1 end end
    equal(table.concat({ v.filter, tostring(v.forSaleOnly), ticked, v.classes.text, v.weaponTypes.text, "'" .. v.search .. "'", sort,
        tostring(v.filtersChanged) }, "/"), "Not collected/false/7/Warlock/All weapon types/''/Price: low to high/false", "every default (slice G: Show Not collected)")
    equal(TransmogCheckerDB.browser.show .. "/" .. tostring(TransmogCheckerDB.browser.forSaleOnly) .. "/" .. TransmogCheckerDB.browser.sort,
        "notCollected/false/priceLow", "the saved values follow")
    equal(TransmogCheckerDB.browser.scanWhenShown, false, "Scan when shown is no filter: untouched")
    sentNothing(c, "reset")
end)

test("slice B the filter-active mark: each filter and the sort alone set it; back to its default clears it", function()
    local c = slotState({ saved = {} })
    local S = state()
    local function changed() return S.View().filtersChanged end
    equal(changed(), false, "nothing at the start")
    for _, way in ipairs({
        -- slice G: the default Show is Not collected, so All is the change
        { "Show", function() S.SetFilter("all") end, function() S.SetFilter("notCollected") end },
        { "For sale only", function() S.SetForSaleOnly(true) end, function() S.SetForSaleOnly(false) end },
        { "Source", function() S.SetSource("other", false) end, function() S.SetSource("other", true) end },
        { "class", function() S.SelectClass(8) end, function() S.SelectClass(9) end },
        { "search", function() S.SetSearch("x") end, function() S.SetSearch("") end },
        { "sort", function() S.SetSort("default") end, function() S.SetSort("priceLow") end },
        { "Scan when shown (no filter)", function() S.SetScanWhenShown(false) end, function() S.SetScanWhenShown(true) end },
    }) do
        way[2]()
        equal(changed(), way[1] ~= "Scan when shown (no filter)", way[1] .. ": the mark")
        way[3]()
        equal(changed(), false, way[1] .. ": cleared")
    end
    S.SelectSlot("mainhand")
    c.advance(1)
    S.SelectWeaponType(S.View().weaponTypes.entries[2].value)
    equal(changed(), true, "weapon type: the mark")
    S.SelectWeaponType(nil)
    equal(changed(), false, "weapon type: cleared")
end)

test("slice B empty states: the Show filter's, For sale only's before and after a scan, the Source filter's, the search's", function()
    local c = sbState(SB_PRICES)
    local S = TC.BrowserState
    S.SetFilter("collected")
    S.SetSource(1, false)
    equal(S.View().empty.text, "No Head appearance shown here comes from the sources ticked.", "Source")
    S.SetSource(1, true)
    S.SetForSaleOnly(true)
    equal(S.View().empty.title, "Not scanned yet", "For sale only before a scan")
    scanned(c)
    equal(tileIDs(S.View()), "1001", "the collected look for sale")
    onlySources({ [6] = true })
    S.SetFilter("all")
    local v = S.View()
    equal(v.empty.title .. "/" .. v.empty.button, "Nothing for sale/Show all appearances", "For sale only after a scan")
    v.empty.action()
    equal(tileIDs(S.View()), "1003", "the button turns For sale only off")
    S.SetSearch("zzz")
    equal(S.View().empty.button, "Clear search", "the search's")
    S.SetSearch("")
    S.SetFilter("pending")
    equal(S.View().empty.text, "No Head appearance for Warlock is bought and not collected.", "Show's")
end)

-- fix B, F5: after a failed scan For sale only's empty state says so, as
-- the status line does, and still offers the scan
test("slice B empty states: For sale only after a failed scan says the auction house did not answer and offers the scan", function()
    local c = sbState(SB_PRICES)
    c.ah.fail = true
    c.ah.answerDelay = 0
    scanned(c)
    local S = TC.BrowserState
    S.SetForSaleOnly(true)
    local v = S.View()
    equal(v.status, "The auction house did not answer.", "the status line")
    equal(#v.tiles, 0, "no tiles")
    equal(v.empty and v.empty.title, "The auction house did not answer.", "the empty state's title, as the status line")
    equal(v.empty.text, "Scan the Head slot again to see which appearances are for sale.", "its text")
    equal(v.empty.button, "Scan slot", "its button")
    local sends = #c.ah.sends
    c.ah.fail = false
    v.empty.action()
    equal(#c.ah.sends, sends + 1, "the button scans")
    c.advance(30)
    equal(tileIDs(S.View()), "1001,1002,1004,1005", "the priced tiles after the scan")
end)

test("slice B saved: the defaults on a first run, the tooltip's settings beside them untouched", function()
    local c = boot({ saved = false })
    equal(TransmogCheckerDB, nil, "nothing saved yet")
    c.fire("ADDON_LOADED", "TransmogChecker")
    local b = TransmogCheckerDB.browser
    equal(table.concat({ tostring(b.scanWhenShown), b.show, tostring(b.forSaleOnly), b.sort }, "/"), "true/notCollected/false/priceLow",
        "the defaults (slice C: the sort by price, G: Show Not collected)")
    local keys = {}
    for k in pairs(b) do keys[#keys + 1] = k end
    table.sort(keys)
    -- ledger (slice D2): the class is the sixth saved value; the armor type the seventh
    equal(table.concat(keys, ","), "armorType,class,forSaleOnly,scanWhenShown,show,slot,sort", "the seven values only (slice C: the slot, D2: the class, the armor type)")
    equal(b.armorType, "all", "the armor type: All armor types")
    equal(b.class, "own", "the class: your own")
    local v = TC.BrowserState.View()
    equal(v.filter .. "/" .. tostring(v.forSaleOnly) .. "/" .. tostring(v.scanWhenShown), "Not collected/false/true", "the view")
    equal(table.concat({ TC.Config.tooltipStyle, tostring(TC.Config.otherItems), tostring(TC.Config.filterBlizzNotCollectedLine),
        tostring(TC.Config.skipPoorAndCommon), tostring(TC.Config.debug) }, "/"), "full/notCollected/nil/true/false", "the tooltip's defaults (slice D1)")
    noErrors(c, "first run")
end)

test("slice B saved: each value is written on change and loaded in the next session; the others are not saved", function()
    local c = boot({ saved = false })
    c.fire("ADDON_LOADED", "TransmogChecker")
    local S = TC.BrowserState
    S.Refresh()
    S.SetScanWhenShown(false)
    S.SetFilter("collected")
    S.SetForSaleOnly(true)
    S.SetSort("priceHigh")
    S.SelectClass(8)
    S.SetSource(1, false)
    S.SetSearch("x")
    local saved = {}
    for k, v in pairs(TransmogCheckerDB.browser) do saved[k] = v end
    equal(table.concat({ tostring(saved.scanWhenShown), saved.show, tostring(saved.forSaleOnly), saved.sort }, "/"),
        "false/collected/true/priceHigh", "written on change")
    local n = 0
    for _ in pairs(saved) do n = n + 1 end
    -- ledger (slice D2): the class is saved too, a single class as your own; the armor type too
    equal(n, 7, "Source and search are not saved (the fifth is the slot, slice C, the sixth the class, D2, the seventh the armor type)")
    equal(saved.class, "own", "Mage is kept as your own class")
    -- the next session: the saved table as the client loads it
    local d = boot({ saved = false })
    TransmogCheckerDB = { browser = saved }
    d.fire("ADDON_LOADED", "TransmogChecker")
    S = TC.BrowserState
    S.Refresh()
    local v = S.View()
    local sort
    for _, e in ipairs(v.sorts) do if e.selected then sort = e.value end end
    equal(table.concat({ tostring(v.scanWhenShown), v.filter, tostring(v.forSaleOnly), sort, v.classes.text, v.search }, "/"),
        "false/Collected/true/priceHigh/Warlock/", "loaded; class and search at their start")
    noErrors(d, "next session")
end)

-- slice G: the default Show is Not collected; the valid saved Show is All
test("slice B saved: Bought, not collected loads as Not collected; malformed values and a malformed table load as the defaults", function()
    for _, case in ipairs({
        { { show = "Bought, not collected", forSaleOnly = true }, "true/notCollected/true/priceLow" },
        { { scanWhenShown = "yes", show = 7, forSaleOnly = {}, sort = "cheap" }, "true/notCollected/false/priceLow" },
        { { scanWhenShown = false, show = "All", sort = "priceLow" }, "false/all/false/priceLow" },
        { "junk", "true/notCollected/false/priceLow" },
    }) do
        local c = boot({ saved = false })
        TransmogCheckerDB = { browser = case[1], hideCollectedAlts = false, skipPoorAndCommon = false }
        c.fire("ADDON_LOADED", "TransmogChecker")
        local b = TransmogCheckerDB.browser
        local what = type(case[1]) == "table" and tostring(case[1].show) or case[1]
        equal(table.concat({ tostring(b.scanWhenShown), b.show, tostring(b.forSaleOnly), b.sort }, "/"), case[2], what .. ": saved")
        local v = TC.BrowserState.View()
        local name = ({ all = "All", notCollected = "Not collected" })[b.show]
        equal(v.filter .. "/" .. tostring(v.forSaleOnly), name .. "/" .. tostring(b.forSaleOnly), what .. ": the view")
        equal(tostring(TC.Config.otherItems) .. "/" .. tostring(TC.Config.skipPoorAndCommon), "always/false",
            what .. ": the tooltip's saved settings kept (slice D1: hideCollectedAlts false is Always)")
        SlashCmdList.TC("alts")
        equal(TC.Config.otherItems, "notCollected", what .. ": /tc alts still toggles")
        equal(b.show, TransmogCheckerDB.browser.show, what .. ": and leaves the browser's values")
        noErrors(c, what)
    end
end)

-- The tab opened with the saved browser values given (default: none, so
-- Scan when shown is on).
local function sbWhole(saved, opts)
    opts = opts or {}
    opts.appearances = opts.appearances or manySlots()
    opts.saved = saved or false
    local c, tabs = visitTwice(opts)
    return c, tabs
end

test("slice B Scan when shown on: nothing before the tab, a scan on showing it and on a slot change, none for a kept scan", function()
    local c, tabs = sbWhole()
    c.advance(10)
    equal(#c.ah.sends, 0, "nothing before the tab is selected")
    tabs[1].scripts.OnClick(tabs[1])
    equal(#c.ah.sends, 1, "the slot scanned on showing the tab")
    equal(TC.BrowserState.View().status, "Scanning Head", "scanning")
    c.advance(30)
    slotButtons(c)[10].scripts.OnClick(slotButtons(c)[10])
    equal(#c.ah.sends, 2, "Legs scanned on selecting it")
    c.advance(30)
    slotButtons(c)[1].scripts.OnClick(slotButtons(c)[1])
    c.advance(30)
    equal(#c.ah.sends, 2, "Head's kept scan is not repeated")
    selectBuy()
    tabs[1].frameRef:Hide()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    equal(#c.ah.sends, 2, "showing the tab again with a kept scan reads nothing")
    noErrors(c, "scan when shown")
end)

test("slice B Scan when shown on: leaving stops the scan; the stopped slot is scanned again when next shown", function()
    local c, tabs = sbWhole()
    c.ah.pageSize = 1
    for i = 1, 6 do c.ah.listings[i] = listing("Item " .. (10001 + i * 10), 10001 + i * 10, i * 100) end
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(0.26)
    selectBuy()
    tabs[1].frameRef:Hide()
    local messages = #c.ah.sends + #c.ah.more
    c.advance(30)
    equal(#c.ah.sends + #c.ah.more, messages, "nothing after leaving")
    tabs[1].scripts.OnClick(tabs[1])
    equal(#c.ah.sends, 2, "scanned again on coming back")
    -- a scan stopped by a slot change: scanned again when the slot is shown again
    slotButtons(c)[10].scripts.OnClick(slotButtons(c)[10])
    c.advance(1)
    equal(#c.ah.sends, 3, "Legs: Head's scan stopped for it")
    c.advance(60)
    slotButtons(c)[1].scripts.OnClick(slotButtons(c)[1])
    c.advance(1)
    equal(#c.ah.sends, 4, "Head scanned again, its scan having been stopped")
    noErrors(c, "stopped")
end)

test("slice B Scan when shown on: no filter, sort, class, weapon type or search change reads the auction house", function()
    local c, tabs = sbWhole()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    local S = TC.BrowserState
    local sends, more, searches = #c.ah.sends, #c.ah.more, #c.ah.searches
    S.SetFilter("notCollected")
    S.SetForSaleOnly(true)
    S.SetSource(1, false)
    S.SetSort("priceLow")
    S.SelectClass(8)
    S.SetSearch("item")
    S.ResetFilters()
    c.advance(30)
    equal(#c.ah.sends .. "/" .. #c.ah.more .. "/" .. #c.ah.searches, sends .. "/" .. more .. "/" .. searches,
        "browses, page requests and searches for Show, For sale only, Source, sort, class, search and Reset")
    slotButtons(c)[12].scripts.OnClick(slotButtons(c)[12])
    c.advance(30)
    equal(#c.ah.sends, sends + 1, "the slot change's scan")
    sends, more = #c.ah.sends, #c.ah.more
    S.SelectWeaponType(S.View().weaponTypes.entries[2].value)
    S.SetForSaleOnly(true)
    S.SetSort("priceHigh")
    c.advance(30)
    equal(#c.ah.sends .. "/" .. #c.ah.more .. "/" .. #c.ah.searches, sends .. "/" .. more .. "/" .. searches,
        "browses, page requests and searches for the weapon type and more choices")
    noErrors(c, "no reads on choices")
end)

test("slice B Scan when shown on: a weapon slot waits for its weapon types and scans every class's", function()
    local c, tabs = sbWhole(nil, { appearances = everyWeapon() })
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    slotButtons(c)[12].scripts.OnClick(slotButtons(c)[12])
    c.advance(30)
    equal(#c.ah.sends, 2, "Head, then Main hand once its weapon types are learnt")
    equal(entriesText(c.ah.sends[2].query), "2.0.-,2.7.-,2.4.-,2.15.-,2.13.-,2.1.-,2.8.-,2.5.-,2.10.-,2.6.-",
        "every class's main hand types")
    noErrors(c, "weapon slot")
end)

-- fix B, F2: the same on a slot with no kept scan (its scan failed), where
-- the auto-scan would not refuse
test("slice B Scan when shown on: on a slot whose scan failed no filter, sort, class, weapon type or search change reads", function()
    local c, tabs = sbWhole(nil, { appearances = everyWeapon() })
    c.ah.fail = true
    c.ah.answerDelay = 0
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    local S = TC.BrowserState
    equal(S.View().status, "The auction house did not answer.", "Head's scan failed")
    local function reads() return #c.ah.sends .. "/" .. #c.ah.more .. "/" .. #c.ah.searches end
    local before = reads()
    local function none(what)
        c.advance(5)
        equal(reads(), before, what .. ": browses/page requests/searches")
    end
    S.SetFilter("notCollected"); none("Show")
    S.SetForSaleOnly(true); none("For sale only on")
    S.SetForSaleOnly(false); none("For sale only off")
    for _, e in ipairs(S.View().sources) do
        S.SetSource(e.value, false); none("Source " .. tostring(e.value) .. " off")
        S.SetSource(e.value, true); none("Source " .. tostring(e.value) .. " on")
    end
    S.SelectClass(8); none("class")
    S.SetSearch("item"); none("search")
    S.SetSort("priceLow"); none("sort")
    S.ResetFilters(); none("Reset")
    slotButtons(c)[12].scripts.OnClick(slotButtons(c)[12])
    c.advance(30)
    equal(S.View().status, "The auction house did not answer.", "Main hand's scan failed")
    before = reads()
    S.SelectWeaponType(S.View().weaponTypes.entries[2].value); none("weapon type")
    S.SelectWeaponType(S.View().weaponTypes.entries[1].value); none("weapon type back")
    S.SetSort("priceHigh"); none("sort on Main hand")
    S.ResetFilters(); none("Reset on Main hand")
    noErrors(c, "no reads on choices after a failure")
end)

-- fix B, F1 (QA-B experiment E4b): the end of the weapon type pass scans
-- only the weapon slot that waited for it
test("slice B Scan when shown on: the weapon type pass's end scans no armor slot, a failed one or after ticking the setting", function()
    local c, tabs = sbWhole(nil, { appearances = everyWeapon() })
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    c.ah.fail = true
    c.ah.answerDelay = 0
    slotButtons(c)[12].scripts.OnClick(slotButtons(c)[12])
    equal(#c.ah.sends, 1, "Main hand waits for the pass")
    slotButtons(c)[1].scripts.OnClick(slotButtons(c)[1])
    slotButtons(c)[2].scripts.OnClick(slotButtons(c)[2])
    equal(#c.ah.sends, 2, "Shoulder scanned on selecting it")
    c.advance(5)
    equal(TC.BrowserState.View().status, "The auction house did not answer.", "Shoulder's scan failed")
    equal(#c.ah.sends, 2, "no further browse when the pass ends on the failed Shoulder")
    noErrors(c, "pass end on a failed armor slot")
    -- the setting ticked while the pass runs, on an armor slot
    local d, tabs2 = sbWhole({ scanWhenShown = false }, { appearances = everyWeapon() })
    tabs2[1].scripts.OnClick(tabs2[1])
    slotButtons(d)[12].scripts.OnClick(slotButtons(d)[12])
    slotButtons(d)[1].scripts.OnClick(slotButtons(d)[1])
    TC.BrowserState.SetScanWhenShown(true)
    d.advance(5)
    sentNothing(d, "the pass's end after ticking the setting on Head")
    noErrors(d, "ticked mid-pass")
end)

test("slice B Scan when shown off: showing the tab and slot changes send nothing; each deliberate click still reads", function()
    local c, tabs = sbWhole({ scanWhenShown = false })
    local id = 1006 * 10 + 1
    c.ah.listings = { listing("Item " .. id, id, 500) }
    tabs[1].scripts.OnClick(tabs[1])
    for _, i in ipairs({ 10, 12, 1 }) do slotButtons(c)[i].scripts.OnClick(slotButtons(c)[i]); c.advance(10) end
    selectBuy()
    tabs[1].frameRef:Hide()
    tabs[1].scripts.OnClick(tabs[1])
    c.advance(30)
    sentNothing(c, "setting off")
    TC.BrowserState.SetFilter("all")
    local frames = tileFrames(c)
    c.click(frames[6].button)
    c.advance(10)
    local checks = #c.ah.sends
    check(checks > 0, "a tile click checks")
    c.click(frames[6].button)
    TC.BrowserState.CheckAgain()
    c.advance(10)
    check(#c.ah.sends > checks, "Check again reads")
    local before = #c.ah.sends
    c.click(scanControl(c))
    c.advance(30)
    equal(#c.ah.sends, before + 1, "the scan control scans")
    noErrors(c, "deliberate clicks")
end)

test("slice B the funnel: For sale only, a Source entry and Scan when shown are checkboxes that keep the menu open; the sort radios", function()
    local c, tabs = sbWhole({ scanWhenShown = false })
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    local function entry(text, list)
        for _, e in ipairs(list or c.menuEntries()) do if e ~= "-" and e.text == text then return e end end
    end
    openMenu(c, funnel)
    check(entry("For sale only").checkbox, "For sale only is a checkbox")
    equal(entry("For sale only").selected, false, "unticked")
    check(c.choose("For sale only"), "ticked")
    check(c.menu ~= nil, "the menu stays open")
    equal(entry("For sale only").selected, true, "asked again, it reads the state: ticked")
    equal(TC.BrowserState.View().forSaleOnly, true, "the state")
    -- ledger (slice E, E4): manySlots' appearances are all World Drop, the
    -- one entry Source lists now (this ticked Quest)
    local source = entry("Source")
    equal(entry("World Drop", source.submenu).selected, true, "World Drop ticked")
    check(c.choose("World Drop"), "World Drop unticked")
    equal(entry("World Drop", entry("Source").submenu).selected, false, "asked again: unticked")
    check(c.choose("Scan prices when the tab opens"), "Scan when shown ticked")
    equal(TransmogCheckerDB.browser.scanWhenShown, true, "saved")
    equal(#c.ah.sends, 0, "ticking it starts no scan")
    funnel:CloseMenu()
    openMenu(c, funnel)
    check(entry("Sort").title, "Sort is a title")
    check(c.choose("Price: high to low"), "a sort radio")
    equal(c.menu, nil, "a radio closes the menu")
    for _, e in ipairs(TC.BrowserState.View().sorts) do
        if e.selected then equal(e.name, "Price: high to low", "the sort chosen") end
    end
    noErrors(c, "funnel checkboxes")
end)

---------------------------------------------------------------- TC-43

-- Collections' search-and-filter category, as /tcprobe slot measured it on
-- 2026-11-26: Head's list had 1 entry of 245 while Collections' filter
-- category was Head with uncollected hidden; Feet listed all 371. The
-- fixture: 40 Head appearances (1001-1040), the first `collected` of them
-- collected, 1031-1040 also hidden by Collections' other filters, and the
-- two hidden visuals; 30 Feet appearances (2001-2030), 2 collected.
local function narrowedFixture(collected)
    local list = Fake.appearances(40, collected or 4)
    for _, a in ipairs(list) do
        if a.id > 1030 and a.id <= 1040 then a.filteredOut = true end
    end
    for _, a in ipairs(Fake.appearances(30, 2, CAT.Feet, 2000)) do list[#list + 1] = a end
    return list
end
-- The state on that fixture, Show All, nothing read yet; Collections' filter
-- category on Head unless opts says. Show All is saved (slice G: the
-- default is Not collected).
local function narrowedState(opts)
    opts = opts or {}
    opts.appearances = opts.appearances or narrowedFixture(opts.collected)
    if opts.filterCategory == nil then opts.filterCategory = CAT.Head end
    if opts.saved == nil then opts.saved = { scanWhenShown = false, show = "All" } end
    return bootState(opts)
end
-- The values written to Collections' search-and-filter category, in order.
local function categoryWrites(c)
    local out = {}
    for _, w in ipairs(c.writes) do
        if w.kind == "category" then out[#out + 1] = tostring(w.value) end
    end
    return table.concat(out, ",")
end
-- Collections' writes as "kind value" in order.
local function writeOrder(c)
    local out = {}
    for _, w in ipairs(c.writes) do out[#out + 1] = w.kind:sub(1, 2) .. w.value end
    return table.concat(out, " ")
end
local AWAY = tostring(CAT.Paired)

test("TC-43 the owner's case: filter category Head, uncollected hidden: Head lists every appearance, at once or a frame later", function()
    for _, lag in ipairs({ "now", "frame" }) do
        local c = narrowedState({ filterLag = lag == "frame" and "frame" or nil })
        local S = TC.BrowserState
        S.Refresh()
        if lag == "frame" then
            local v = S.View()
            equal(#v.tiles, 0, lag .. ": no tiles while the read waits")
            equal(v.empty, nil, lag .. ": no empty state while the read waits")
            equal(categoryWrites(c), AWAY, lag .. ": pointed away, not back yet")
            c.frame()
        end
        local v = S.View()
        equal(v.count, "40 appearances", lag .. ": every Head appearance")
        equal(#v.tiles, 24, lag .. ": tiles")
        equal(v.empty, nil, lag .. ": no empty state")
        equal(categoryWrites(c), AWAY .. ",1", lag .. ": pointed away, then back on Head")
        equal(c.collections.filterCategory, CAT.Head, lag .. ": Collections' filter category as found")
        equal(S.lastError, nil, lag .. ": no error")
        c.advance(1)
        S.Refresh()
        equal(categoryWrites(c), AWAY .. ",1", lag .. ": nothing more written")
        noErrors(c, lag)
    end
end)

test("TC-43 the owner's case with nothing listed as found: Head is not 'No appearances found'", function()
    local c = narrowedState({ collected = 0 })
    TC.BrowserState.Refresh()
    local v = TC.BrowserState.View()
    equal(v.count, "40 appearances", "every Head appearance")
    equal(v.empty, nil, "no empty state")
    equal(c.collections.filterCategory, CAT.Head, "filter category as found")
end)

test("TC-43 Feet, not the filter category, is read once and nothing is written", function()
    local c = narrowedState()
    TC.BrowserState.SelectSlot("feet")
    equal(TC.BrowserState.View().count, "30 appearances", "every Feet appearance")
    equal(#c.writes, 0, "writes to Collections")
    equal(c.listCalls, 1, "list reads")
end)

test("TC-43 nothing is written when no read is narrowed", function()
    for _, opts in ipairs({ { filterCategory = false }, { uncollectedShown = true, appearances = Fake.appearances(40, 4) } }) do
        local c = narrowedState(opts)
        TC.BrowserState.Refresh()
        c.advance(1)
        equal(TC.BrowserState.View().count, "40 appearances", "every Head appearance")
        equal(#c.writes, 0, "writes to Collections")
    end
end)

test("TC-43 a raise in the list read after pointing away puts the filter category back", function()
    -- the narrowed read is call 1, the read pointed away call 2, the next frame's call 3
    for _, case in ipairs({ { at = 2 }, { at = 3, filterLag = "frame" } }) do
        local what = "raise on read " .. case.at
        local c = narrowedState({ listRaisesOn = { [case.at] = true }, filterLag = case.filterLag })
        local ok, err = pcall(TC.BrowserState.Refresh)
        check(ok, what .. ": no error from Refresh: " .. tostring(err))
        c.frame()
        equal(categoryWrites(c), AWAY .. ",1", what .. ": pointed away and back")
        equal(c.collections.filterCategory, CAT.Head, what .. ": filter category as found")
        check(TC.BrowserState.lastError and TC.BrowserState.lastError:find("GetCategoryAppearances failed", 1, true),
            what .. ": the error recorded, got " .. tostring(TC.BrowserState.lastError))
        c.advance(1)
        equal(categoryWrites(c), AWAY .. ",1", what .. ": nothing more written")
    end
end)

test("TC-43 the filter category is back on Head when the tab is left, the window closes or the slot changes during the frame's wait", function()
    for _, way in ipairs({ "tab left", "window closed", "slot changed" }) do
        local c, tabs = visitTwice({ appearances = narrowedFixture(), filterCategory = CAT.Head, filterLag = "frame",
            saved = { scanWhenShown = false, show = "All" } })
        tabs[1].scripts.OnClick(tabs[1])
        equal(categoryWrites(c), AWAY, way .. ": pointed away while it waits")
        if way == "tab left" then
            selectBuy()
        elseif way == "window closed" then
            c.closeAuction()
        else
            TC.BrowserState.SelectSlot("feet")
        end
        if way ~= "slot changed" then
            equal(categoryWrites(c), AWAY .. ",1", way .. ": back at once")
        end
        c.advance(1)
        equal(categoryWrites(c), AWAY .. ",1", way .. ": back, and nothing more written")
        equal(c.collections.filterCategory, CAT.Head, way .. ": filter category as found")
        if way == "slot changed" then
            equal(TC.BrowserState.View().count, "30 appearances", way .. ": Feet")
            TC.BrowserState.SelectSlot("head")
            equal(TC.BrowserState.View().count, "40 appearances", way .. ": Head, from the frame's read")
            equal(categoryWrites(c), AWAY .. ",1", way .. ": nothing more written for Head")
        end
        noErrors(c, way)
        sentNothing(c, way)
    end
end)

test("TC-43 nothing is written to Collections before the browser's tab is selected", function()
    local c = login({ appearances = narrowedFixture(), filterCategory = CAT.Head, saved = { scanWhenShown = false, show = "All" } })
    c.openAuction()
    c.closeAuction()
    c.openAuction()
    c.advance(1)
    equal(#c.writes, 0, "writes before the tab is selected")
    local tab = tabsOf(c)[1]
    tab.scripts.OnClick(tab)
    equal(categoryWrites(c), AWAY .. ",1", "writes once the tab is shown")
    check(countShown(c) and countShown(c).text == "40 appearances", "the count drawn")
    noErrors(c, "before the tab")
    sentNothing(c, "before the tab")
end)

test("TC-43 a write that fires TRANSMOG_COLLECTION_UPDATED reads once and loops nothing", function()
    for _, lag in ipairs({ false, "frame" }) do
        local c, tabs = visitTwice({ appearances = narrowedFixture(), filterCategory = CAT.Head, filterCategoryFires = true,
            filterLag = lag or nil, saved = { scanWhenShown = false, show = "All" } })
        tabs[1].scripts.OnClick(tabs[1])
        c.advance(1)
        equal(categoryWrites(c), AWAY .. ",1", tostring(lag) .. ": writes")
        equal(TC.BrowserState.View().count, "40 appearances", tostring(lag) .. ": every Head appearance")
        noErrors(c, tostring(lag))
    end
end)

test("TC-43 a weapon slot with one narrowed category lists it whole and puts the filter category back", function()
    local list = manySlots()
    for _, a in ipairs(list) do
        if a.category == CAT.Dagger and a.id > 3005 then a.filteredOut = true end
    end
    local c = slotState({ appearances = list, filterCategory = CAT.Dagger })
    state().SelectSlot("mainhand")
    c.advance(1)
    -- the Warlock's main hand: daggers and one-handed swords (CAN_LEARN)
    equal(state().View().count, "18 appearances", "every dagger and sword")
    equal(categoryWrites(c), AWAY .. "," .. CAT.Dagger, "pointed away and back on Daggers")
    equal(c.collections.filterCategory, CAT.Dagger, "filter category as found")
    noErrors(c, "weapon slot")
end)

test("TC-43 the weapon type pass and the unfiltered read never interleave their writes", function()
    -- the pass runs when Head is read: Head waits for the pass, then is read
    local c = narrowedState({ appearances = manySlots(), filterCategory = CAT.Head })
    local S = TC.BrowserState
    S.SelectSlot("mainhand")
    S.SelectSlot("head")
    local v = S.View()
    equal(v.empty, nil, "pass running: no empty state for Head")
    equal(categoryWrites(c), "", "pass running: nothing written to the filter category")
    c.advance(1)
    equal(S.View().count, "370 appearances", "Head whole once the pass ended")
    local order = writeOrder(c)
    check(order:find("ca" .. AWAY .. " ca1$"), "the category writes come last, got " .. order)
    check(not order:find("ca.-cl"), "no class write after a category write, got " .. order)
    equal(c.collections.classFilter, 9, "class filter as found")
    -- the unfiltered read waits a frame when the pass would start: the pass waits for it
    c = narrowedState({ appearances = manySlots(), filterCategory = CAT.Head, filterLag = "frame" })
    S = TC.BrowserState
    S.Refresh()
    S.SelectSlot("mainhand")
    c.advance(1)
    order = writeOrder(c)
    check(order:find("^ca" .. AWAY .. " ca1 cl"), "the pass writes after the filter category is back, got " .. order)
    equal(c.collections.filterCategory, CAT.Head, "filter category as found")
    equal(c.collections.classFilter, 9, "class filter as found")
    equal(S.View().count, "18 appearances", "main hand listed")
    S.SelectSlot("head")
    equal(S.View().count, "370 appearances", "Head from the frame's read")
    noErrors(c, "pass and read")
end)

test("TC-43 a client without the set call or the total behaves as today", function()
    for _, missing in ipairs({ "noFilterCategorySet", "noCategoryTotal" }) do
        local c = narrowedState({ [missing] = true, collected = 0 })
        local ok, err = pcall(TC.BrowserState.Refresh)
        check(ok, missing .. ": no error: " .. tostring(err))
        c.advance(1)
        noneFound(TC.BrowserState.View(), missing)
        equal(#c.writes, 0, missing .. ": writes")
        equal(TC.BrowserState.lastError, nil, missing .. ": no error recorded")
        noErrors(c, missing)
    end
end)

test("TC-43 a read still short a frame later is taken, recorded in lastError, and not tried again", function()
    for _, collected in ipairs({ 4, 0 }) do
        local what = collected .. " listed"
        local c = narrowedState({ filterLag = "never", collected = collected })
        local S = TC.BrowserState
        S.Refresh()
        c.frame()
        if collected > 0 then
            equal(S.View().count, "4 appearances", what .. ": the short list")
        else
            noneFound(S.View(), what)
        end
        check(S.lastError and S.lastError:find((collected + 2) .. " of 42", 1, true), what .. ": recorded, got " .. tostring(S.lastError))
        for _ = 1, 3 do S.Refresh() c.frame() end
        c.advance(1)
        equal(categoryWrites(c), AWAY .. ",1", what .. ": one try")
        equal(c.collections.filterCategory, CAT.Head, what .. ": filter category as found")
    end
end)

test("TC-43 Collections shown: nothing is written and the list is as the client gives it", function()
    local c = narrowedState()
    CollectionsJournal = { IsShown = function() return true end }
    local ok, err = pcall(TC.BrowserState.Refresh)
    CollectionsJournal = nil
    check(ok, "no error: " .. tostring(err))
    equal(#c.writes, 0, "writes")
    equal(TC.BrowserState.View().count, "4 appearances", "the narrowed list")
    check(TC.BrowserState.lastError and TC.BrowserState.lastError:find("Collections", 1, true),
        "recorded, got " .. tostring(TC.BrowserState.lastError))
end)

-- An appearance of the category counted in its totals and never listed (the
-- QA's E1): a category short for a reason other than Collections' filters.
local function withUnlisted(list, category, first)
    local a = Fake.appearances(1, 0, category, first)[1]
    a.unlisted = true
    list[#list + 1] = a
    return list
end

test("TC-43 F1 an armor slot short for another reason causes no write; the filter category stays as found", function()
    local c = narrowedState({ appearances = withUnlisted(narrowedFixture(), CAT.Feet, 2100) })
    local S = TC.BrowserState
    S.Refresh()
    equal(categoryWrites(c), AWAY .. ",1", "Head: pointed away and back")
    S.SelectSlot("feet")
    c.advance(1)
    equal(S.View().count, "30 appearances", "Feet as listed")
    equal(categoryWrites(c), AWAY .. ",1", "nothing written for Feet")
    equal(c.collections.filterCategory, CAT.Head, "filter category as found")
    equal(S.lastError, nil, "no note")
    S.SelectSlot("head")
    S.SelectSlot("feet")
    c.advance(1)
    equal(categoryWrites(c), AWAY .. ",1", "nothing more written")
    equal(c.collections.filterCategory, CAT.Head, "filter category as found at the end")
end)

test("TC-43 F1 a weapon slot: a short category beside the narrowed one causes no write; the filter ends as found", function()
    local list = withUnlisted(manySlots(), CAT.OneHSword, 4100)
    for _, a in ipairs(list) do
        if a.category == CAT.Dagger and a.id > 3005 then a.filteredOut = true end
    end
    local c = slotState({ appearances = list, filterCategory = CAT.Dagger })
    state().SelectSlot("mainhand")
    c.advance(1)
    equal(state().View().count, "18 appearances", "every dagger and listed sword")
    equal(categoryWrites(c), AWAY .. "," .. CAT.Dagger, "pointed away and back on Daggers only")
    equal(c.collections.filterCategory, CAT.Dagger, "filter category as found")
    noErrors(c, "weapon slot, short swords")
end)

test("TC-43 F1 a client without GetFilteredCategoryTotal writes nothing and lists as today", function()
    local c = narrowedState({ noFilteredTotal = true })
    local ok, err = pcall(TC.BrowserState.Refresh)
    check(ok, "no error: " .. tostring(err))
    c.advance(1)
    equal(TC.BrowserState.View().count, "4 appearances", "the list as found")
    equal(#c.writes, 0, "writes")
end)

test("TC-43 F3 a refused restore is recorded and tried once more on the next frame, no loop", function()
    for _, lag in ipairs({ false, "frame" }) do
        local what = "lag " .. tostring(lag)
        -- set call 1 points away, call 2 puts back, call 3 is the retry
        local c = narrowedState({ categoryRaisesOn = { [2] = true }, filterLag = lag or nil })
        local S = TC.BrowserState
        local ok, err = pcall(S.Refresh)
        check(ok, what .. ": no error: " .. tostring(err))
        c.advance(1)
        equal(c.collections.filterCategory, CAT.Head, what .. ": filter category as found after the retry")
        equal(categoryWrites(c), AWAY .. ",1", what .. ": away, then back on the retry")
        check(S.lastError and S.lastError:find("not put back", 1, true), what .. ": recorded, got " .. tostring(S.lastError))
        c = narrowedState({ categoryRaisesOn = { [2] = true, [3] = true }, filterLag = lag or nil })
        S = TC.BrowserState
        ok, err = pcall(S.Refresh)
        check(ok, what .. ", both refused: no error: " .. tostring(err))
        c.advance(1)
        check(S.lastError and S.lastError:find("not put back", 1, true),
            what .. ", both refused: recorded, got " .. tostring(S.lastError))
        equal(c.categorySetCalls, 3, what .. ", both refused: one retry")
        S.Refresh()
        c.advance(1)
        equal(c.categorySetCalls, 3, what .. ", both refused: nothing tried after")
    end
end)

test("TC-43 F4 Collections moving the filter category during the frame's wait is left as it is", function()
    local c = narrowedState({ filterLag = "frame" })
    local S = TC.BrowserState
    S.Refresh()
    equal(categoryWrites(c), AWAY, "pointed away while it waits")
    -- Collections opened for the first time: its SetActiveSlot writes a category
    C_TransmogCollection.SetSearchAndFilterCategory(CAT.Feet)
    c.advance(1)
    equal(categoryWrites(c), AWAY .. "," .. CAT.Feet, "our restore did not overwrite Collections' write")
    equal(c.collections.filterCategory, CAT.Feet, "filter category where Collections put it")
    equal(S.View().count, "40 appearances", "Head whole")
end)

test("TC-43 F5 a pointed-away read that raises is tried once per category per visit", function()
    for _, lag in ipairs({ false, "frame" }) do
        local what = "lag " .. tostring(lag)
        local c = narrowedState({ listRaisesAway = true, filterLag = lag or nil })
        for _ = 1, 10 do
            pcall(TC.BrowserState.Refresh)
            c.frame()
        end
        equal(categoryWrites(c), AWAY .. ",1", what .. ": one try")
        equal(c.collections.filterCategory, CAT.Head, what .. ": filter category as found")
        equal(TC.BrowserState.View().count, "4 appearances", what .. ": the list as found")
    end
end)

test("TC-43 F6 a raising total takes the list as it is and writes nothing", function()
    local c = narrowedState({ totalRaises = true })
    local ok, err = pcall(TC.BrowserState.Refresh)
    check(ok, "no error: " .. tostring(err))
    c.advance(1)
    equal(TC.BrowserState.View().count, "4 appearances", "the list as found")
    equal(#c.writes, 0, "writes")
end)

test("TC-43 F7 a list narrowed while Collections is shown is read again, and widened once Collections is closed", function()
    local shown = { IsShown = function() return true end }
    local ok, err = pcall(function()
        for _, way in ipairs({ "refresh", "selection" }) do
            local c = narrowedState()
            local S = TC.BrowserState
            CollectionsJournal = shown
            S.Refresh()
            equal(S.View().count, "4 appearances", way .. ": the narrowed list shown")
            local calls = c.listCalls
            if way == "refresh" then
                S.Refresh()
                check(c.listCalls > calls, way .. ": read again while Collections is shown")
                CollectionsJournal = nil
                S.Refresh()
            else
                S.SelectSlot("feet")
                CollectionsJournal = nil
                S.SelectSlot("head")
            end
            c.advance(1)
            equal(S.View().count, "40 appearances", way .. ": widened once Collections is closed")
            equal(categoryWrites(c), AWAY .. ",1", way .. ": pointed away and back once")
            equal(c.collections.filterCategory, CAT.Head, way .. ": filter category as found")
        end
    end)
    CollectionsJournal = nil
    check(ok, tostring(err))
end)

test("TC-43 item 6: a slot whose only entries are hidden visuals says no appearances were found, on screen", function()
    local c, tabs = visitTwice({ appearances = { { id = 7, uiOrder = 1, sources = { 71 }, hide = true } },
        saved = { scanWhenShown = false } })
    tabs[1].scripts.OnClick(tabs[1])
    noneFound(TC.BrowserState.View(), "hidden only")
    check(textShown(c, NO_APPEARANCES), "the text drawn")
    sentNothing(c, "hidden only")
end)

-- item 8: an appearance whose sources have no source type, permanently
-- (item 271215 in game: sourceType nil, no drops, its data loaded)
local function withoutTypes(ids)
    local real = C_TransmogCollection.GetAppearanceSources
    C_TransmogCollection.GetAppearanceSources = function(id, ...)
        local r = real(id, ...)
        for _, s in ipairs(r or {}) do
            if ids == nil or ids[id] then s.sourceType = nil end
        end
        return r
    end
end

test("TC-43 item 8: no source type: the tile tooltip has no source line, the Source filter counts it as Other", function()
    bootState({ appearances = { { id = 2, uiOrder = 1, sources = { 21 }, sourceTypes = { 4 } } }, saved = { scanWhenShown = false } })
    local S = TC.BrowserState
    S.Refresh()
    local appearance = S.View().tiles[1].appearance
    local known = stateTip(appearance)
    check(known:find("\nWorld Drop", 1, true), "the known type's line, got " .. known)
    withoutTypes()
    local unknown = stateTip(appearance)
    equal(unknown, (known:gsub("\nWorld Drop", "")), "the same tooltip without the source line")
    onlySources({ other = true })
    equal(tileIDs(S.View()), "2", "Other only: shown")
    for _, e in ipairs(S.View().sources) do S.SetSource(e.value, e.value ~= "other") end
    equal(tileIDs(S.View()), "", "every named type but not Other: not shown")
end)

test("TC-43 item 8: 30 appearances without a source type cost no source read per keystroke, one per Refresh", function()
    local c = bootState({ appearances = Fake.appearances(30, 0), saved = { scanWhenShown = false } })
    withoutTypes()
    local S = TC.BrowserState
    S.Refresh()
    S.SetListener(function() S.View() end)
    onlySources({ [2] = true })
    local base = c.sourcesCalls or 0
    for _, text in ipairs({ "i", "it", "ite", "item" }) do S.SetSearch(text) end
    equal((c.sourcesCalls or 0) - base, 0, "source reads over four keystrokes")
    S.Refresh()
    S.View()
    equal((c.sourcesCalls or 0) - base, 30, "a Refresh reads each once again")
end)

---------------------------------------------------------------- Slice C: the owner's second in-game pass

-- item 4: the sort's default is Price: low to high
test("slice C sort: Price: low to high on a first run, for a missing or malformed saved sort, with no filter-active mark", function()
    for _, case in ipairs({ { nil, "first run" }, { {}, "missing" }, { { sort = "cheap" }, "malformed" },
        { { sort = 7 }, "not a string" } }) do
        local c = boot({ saved = false })
        TransmogCheckerDB = case[1] and { browser = case[1] } or nil
        c.fire("ADDON_LOADED", "TransmogChecker")
        equal(TransmogCheckerDB.browser.sort, "priceLow", case[2] .. ": saved")
        local v, marked = TC.BrowserState.View(), nil
        for _, e in ipairs(v.sorts) do if e.selected then marked = e.name end end
        equal(marked, "Price: low to high", case[2] .. ": marked")
        equal(v.filtersChanged, false, case[2] .. ": no filter-active mark")
        noErrors(c, case[2])
    end
end)

test("slice C sort: a saved \"default\" keeps the game's order, named Collections order; Reset gives Price: low to high", function()
    local c = sbState(SB_PRICES, { saved = { scanWhenShown = false, show = "All", sort = "default" } })
    scanned(c)
    local S = TC.BrowserState
    local names = {}
    for i, e in ipairs(S.View().sorts) do names[i] = e.value .. "=" .. e.name .. (e.selected and "*" or "") end
    equal(table.concat(names, "|"), "default=Collections order*|priceLow=Price: low to high|priceHigh=Price: high to low",
        "the choices with their stored values, the saved one marked")
    equal(tileIDs(S.View()), "1001,1002,1003,1004,1005,1006", "Collections order: the game's order")
    equal(S.View().filtersChanged, true, "Collections order differs from the default: the mark")
    -- slice G: Show on its default, Not collected, so only the sort can mark
    S.SetFilter("notCollected")
    S.SetSort("priceLow")
    equal(S.View().filtersChanged, false, "Price: low to high: no mark")
    equal(TransmogCheckerDB.browser.sort, "priceLow", "stored as priceLow")
    S.SetSort("default")
    equal(TransmogCheckerDB.browser.sort, "default", "Collections order stored as default")
    S.ResetFilters()
    equal(TransmogCheckerDB.browser.sort .. " " .. tileIDs(S.View()), "priceLow 1004,1002,1005,1003,1006",
        "Reset: stored and drawn by price (slice G: under Not collected, without the collected 1001)")
    equal(S.View().filtersChanged, false, "and no mark")
    equal(#c.ah.sends, 1, "the scan only")
end)

-- item 5: the selected slot is remembered
test("slice C slot: the selected slot is saved; the next visit and the next session open on it", function()
    local c, tabs = visitTwice({ appearances = manySlots(), saved = { scanWhenShown = false } })
    tabs[1].scripts.OnClick(tabs[1])
    slotButtons(c)[10].scripts.OnClick(slotButtons(c)[10])
    equal(TransmogCheckerDB.browser.slot, "legs", "saved on selecting Legs")
    c.closeAuction()
    c.openAuction()
    tabs[1].scripts.OnClick(tabs[1])
    equal(chosenSlot(TC.BrowserState.View()), "Legs", "the next visit opens on Legs")
    check(visible(slotButtons(c)[10].ring) and not visible(slotButtons(c)[1].ring), "the ring on Legs")
    local saved = {}
    for k, v in pairs(TransmogCheckerDB.browser) do saved[k] = v end
    local d = boot({ saved = false })
    TransmogCheckerDB = { browser = saved }
    d.fire("ADDON_LOADED", "TransmogChecker")
    TC.BrowserState.Refresh()
    equal(chosenSlot(TC.BrowserState.View()), "Legs", "the next session opens on Legs")
    sentNothing(c, "slot saved")
    noErrors(d, "next session")
end)

test("slice C slot: an unknown or malformed saved slot loads as Head", function()
    for _, value in ipairs({ "boots", 1, "Legs", true }) do
        local c = boot({ saved = false })
        TransmogCheckerDB = { browser = { slot = value } }
        c.fire("ADDON_LOADED", "TransmogChecker")
        equal(TransmogCheckerDB.browser.slot, "head", tostring(value) .. ": saved")
        equal(chosenSlot(TC.BrowserState.View()), "Head", tostring(value) .. ": the view")
        noErrors(c, tostring(value))
    end
end)

test("slice C slot: with Scan when shown on, showing the tab scans the remembered slot", function()
    local c, tabs = sbWhole({ slot = "legs" })
    tabs[1].scripts.OnClick(tabs[1])
    equal(#c.ah.sends, 1, "one scan on showing the tab")
    equal(TC.BrowserState.View().status, "Scanning Legs", "of Legs")
    noErrors(c, "remembered slot scanned")
end)

-- item 6: the Source filter, entry by entry
test("slice C Source: an appearance with a source of each type passes with only that entry ticked, type 1 among them", function()
    local list = {}
    for n = 1, 6 do list[n] = { id = 100 + n, uiOrder = 10 - n, sources = { 1000 + n }, sourceTypes = { n } } end
    -- one appearance, two items: a boss drop and a world drop
    list[7] = { id = 107, uiOrder = 0, sources = { 1071, 1072 }, sourceTypes = { 1, 4 } }
    local c = bootState({ appearances = list, saved = { scanWhenShown = false, sort = "default" } })
    local S = TC.BrowserState
    S.Refresh()
    for n = 1, 6 do
        onlySources({ [n] = true })
        local expected = tostring(100 + n) .. ((n == 1 or n == 4) and ",107" or "")
        equal(tileIDs(S.View()), expected, "only entry " .. n .. " ticked")
    end
    onlySources({ other = true })
    equal(tileIDs(S.View()), "", "Other only: none")
    sentNothing(c, "source types")
end)

---------------------------------------------------------------- Slice D2: the settings page, its entry points, the funnel art

-- in a function of its own: the main chunk is at its limit of 200 locals
local function sliceD2()

-- The tooltip fixture on a client with the settings API (opts.settings
-- false: without it); a first run unless opts.saved says otherwise.
local function d2(opts)
    local o = { saved = false, settings = true }
    for k, v in pairs(opts or {}) do o[k] = v end
    if o.settings == false then o.settings = nil end
    return tipFixture(o)
end
local function said(c, msg)
    local from = #c.printed
    SlashCmdList.TC(msg)
    local out = {}
    for i = from + 1, #c.printed do out[#out + 1] = plain(c.printed[i]) end
    return table.concat(out, "\n")
end
-- The addon's category, and its page's rows as the list draws them.
local function category(c) return c.settings.addon[1] end
local function page(c) return (c.settingsPage(category(c).ID)) end
local function row(c, name)
    for _, r in ipairs(page(c)) do if r.name == name then return r end end
end
local function settingOf(c, name) return row(c, name).init.data.setting end
local function optionsText(r)
    local out = {}
    for i, o in ipairs(r.options) do out[i] = o.value .. "=" .. o.label end
    return table.concat(out, "|")
end
-- slice E, E3: the labels reworded
local LABELS = { "Show collection status", "Tooltip style", "\"Not collected\" text color",
    "Other items with this look", "Lowest auction price",
    "Include grey & white items", "Scan prices when tab opens" }
-- The stored values the seven controls stand for, in the page's order.
local function stored()
    local db = TransmogCheckerDB
    return table.concat({ tostring(db.tooltipShow), db.tooltipStyle, db.notCollectedColor, db.otherItems,
        tostring(db.lowestPrice), tostring(db.skipPoorAndCommon), tostring(db.browser.scanWhenShown) }, "/")
end
local FIRST_RUN = "true/full/orange/notCollected/true/true/true"
local HELP_WITH_PAGE = "TC: /tc opens the settings.\nTC: /tc look <item link or id> shows the item's look on the Appearances tab of the open auction house.\nTC: /tc debug turns debug output on or off."
local OLD_HELP = "TC: /tc lists these commands.\nTC: /tc help lists these commands.\nTC: /tc look <item link or id> shows the item's look on the Appearances tab of the open auction house.\nTC: /tc debug turns debug output on or off."
local FUNNEL_FILE = "Interface\\AddOns\\TransmogChecker\\Media\\funnel"
local GEAR = "common-dropdown-a-button-settings-shadowless"
-- The page's preview, as text: for each sample tooltip its shown lines,
-- "left | right", joined by newlines; nil before the page is shown.
local function previewTexts(c)
    local frame
    for _, f in ipairs(c.settings.frames) do frame = f.frame end
    if not frame then return nil end
    local out = {}
    local content = frame.children[1]
    for _, sample in ipairs(content.children) do
        if sample.kind == "Frame" and visible(sample) then
            local lines = {}
            for _, r in ipairs(sample.children) do
                if r.kind == "Frame" and visible(r) then
                    local left, right = r.children[1], r.children[2]
                    local text = plain(left.text or "")
                    if right.shown and right.text and right.text ~= "" then text = text .. " | " .. plain(right.text) end
                    lines[#lines + 1] = (text:gsub("|T[^|]*ReadyCheck%-Ready[^|]*|t ?", "[check]")
                        :gsub("|T[^|]*UI%-GearManager%-ItemIntoBag[^|]*|t ?", "[bag]"))
                end
            end
            out[#out + 1] = table.concat(lines, "\n")
        end
    end
    return out
end
-- The preview's line whose left text starts with text: its left font string.
local function previewLine(c, text)
    for _, w in ipairs(c.widgets) do
        if w.kind == "FontString" and visible(w) and w.text and plain(w.text):find(text, 1, true) == 1 then return w end
    end
end

test("D2 page: one AddOns category with the preview, two sections and the seven settings with the page's labels, tooltips, defaults and choices", function()
    local c = d2()
    equal(#c.settings.addon, 1, "one addon category")
    equal(category(c).name, "TransmogChecker", "named for the addon")
    local kinds = {}
    for i, r in ipairs(page(c)) do kinds[i] = r.kind .. ":" .. tostring(r.name) end
    equal(table.concat(kinds, "|"), "panel:nil|dropdown:Language|header:Item tooltip|checkbox:Show collection status|"
        .. "dropdown:Tooltip style|dropdown:\"Not collected\" text color|dropdown:Other items with this look|"
        .. "checkbox:Lowest auction price|checkbox:Include grey & white items|"
        .. "header:Appearances tab|checkbox:Scan prices when tab opens", "the rows in the page's order")
    local tips = {
        "Adds lines to item tooltips that say whether the item's appearance is collected.",
        "Full: the status, how to collect it, the lowest price and other items. Compact: the status on the item's name line.",
        "The color of \"Not collected\" on item tooltips.",
        "Lists the other items that give the same appearance. Full shows where each comes from; Compact shows only how many.",
        "Shows the lowest auction price the Appearances tab has seen for this appearance since you logged in or reloaded. Full style only.",
        "Also shows collection status on grey (Poor) and white (Common) items.",
        "Scans the auction house for the selected slot each time the Appearances tab is shown.",
    }
    local defaults = { true, "full", "orange", "notCollected", true, false, true }
    for i, label in ipairs(LABELS) do
        local r = row(c, label)
        equal(r.tooltip, tips[i], label .. ": tooltip")
        equal(r.init.data.setting:GetDefaultValue(), defaults[i], label .. ": default")
        equal(r.value, defaults[i], label .. ": first-run value")
    end
    equal(optionsText(row(c, "Tooltip style")), "full=Full|compact=Compact", "Style's choices")
    equal(optionsText(row(c, "\"Not collected\" text color")), "orange=|cFFFF7F00Orange|r|lightBlue=|cFF87ABFFLight blue|r|white=White",
        "the colour presets, each in its colour")
    equal(optionsText(row(c, "Other items with this look")), "notCollected=Only when not collected|always=Always|off=Never", "Other items' choices")
    equal(stored(), FIRST_RUN, "the stored values")
    noErrors(c, "page")
    sentNothing(c, "page")
end)

test("D2 page: a change on the page reaches the stored value and the next tooltip; rows grey out with Show off and Lowest price in Compact", function()
    local c = d2()
    local function lines(itemID)
        local out = {}
        for i, text in ipairs(c.hoverItem(itemLink(itemID))) do out[i] = plain(text) end
        return out
    end
    equal(lines(505)[2], "Not collected", "full: the status after the blank line")
    settingOf(c, "Tooltip style"):SetValue("compact")
    equal(TransmogCheckerDB.tooltipStyle, "compact", "stored")
    local compact = lines(505)
    equal(compact[1] .. " (" .. #compact .. ")", "Not collected +2 items (1)", "the next tooltip is compact")
    check(not row(c, "Lowest auction price").enabled, "Lowest price greyed in Compact")
    check(row(c, "Tooltip style").enabled, "the others stay enabled")
    local styleVariable = settingOf(c, "Tooltip style"):GetVariable()
    local on = row(c, "Lowest auction price").init.evaluateOn or {}
    check(on[1] == styleVariable or on[2] == styleVariable, "Lowest price re-evaluated when the style changes")
    settingOf(c, "Tooltip style"):SetValue("full")
    settingOf(c, "\"Not collected\" text color"):SetValue("white")
    c.hoverItem(itemLink(505))
    local status = GameTooltip.lines[2]
    equal(status.r .. "," .. status.g .. "," .. status.b, "1,1,1", "the next status in white")
    settingOf(c, "Other items with this look"):SetValue("off")
    equal(TransmogCheckerDB.otherItems, "off", "Other items stored")
    settingOf(c, "Lowest auction price"):SetValue(false)
    equal(TransmogCheckerDB.lowestPrice, false, "Lowest price stored")
    equal(#lines(701), 0, "a grey item: no line")
    settingOf(c, "Include grey & white items"):SetValue(true)
    equal(TransmogCheckerDB.skipPoorAndCommon, false, "Grey and white items on: skipped no longer")
    check(#lines(701) > 0, "the grey item gets its lines")
    settingOf(c, "Show collection status"):SetValue(false)
    equal(TransmogCheckerDB.tooltipShow, false, "Show stored")
    equal(#lines(505), 0, "Show off: no line")
    for i = 2, 6 do check(not row(c, LABELS[i]).enabled, LABELS[i] .. " greyed with Show off") end
    check(row(c, "Show collection status").enabled and row(c, "Scan prices when tab opens").enabled, "Show and Scan stay enabled")
    settingOf(c, "Scan prices when tab opens"):SetValue(false)
    equal(TransmogCheckerDB.browser.scanWhenShown, false, "Scan when shown stored in the browser's table")
    noErrors(c, "page changes")
    sentNothing(c, "page changes")
end)

test("D2 one source of truth: /tc alts, /tc skipgreys and the funnel's Scan when shown reach the page and redraw its control; the page reaches the funnel", function()
    local c, tabs = visitTwice({ appearances = manySlots(), settings = true, saved = { scanWhenShown = false } })
    tabs[1].scripts.OnClick(tabs[1])
    local function signals(name) return c.settings.notified[settingOf(c, name):GetVariable()] or 0 end
    local before = signals("Other items with this look")
    said(c, "alts")
    equal(row(c, "Other items with this look").value, "always", "/tc alts: the page's value")
    check(signals("Other items with this look") > before, "/tc alts: the shown control told")
    before = signals("Include grey & white items")
    said(c, "skipgreys")
    equal(row(c, "Include grey & white items").value, true, "/tc skipgreys: the page's value")
    check(signals("Include grey & white items") > before, "/tc skipgreys: the shown control told")
    equal(row(c, "Scan prices when tab opens").value, false, "Scan when shown off as saved")
    before = signals("Scan prices when tab opens")
    check(funnelPick(c, "Scan prices when the tab opens"), "the funnel's checkbox")
    equal(row(c, "Scan prices when tab opens").value, true, "the funnel's tick: the page's value")
    check(signals("Scan prices when tab opens") > before, "the funnel's tick: the shown control told")
    settingOf(c, "Scan prices when tab opens"):SetValue(false)
    openMenu(c, funnelOf(c))
    local ticked
    for _, e in ipairs(c.menuEntries()) do if e ~= "-" and e.text == "Scan prices when the tab opens" then ticked = e.selected end end
    funnelOf(c):CloseMenu()
    equal(ticked, false, "the page's change: the funnel's checkbox")
    -- a change made through the page itself is told once, by the setting
    before = signals("Tooltip style")
    settingOf(c, "Tooltip style"):SetValue("compact")
    equal(signals("Tooltip style") - before, 1, "one signal for a change on the page")
    noErrors(c, "one source of truth")
    sentNothing(c, "one source of truth")
end)

test("D2 Defaults restores each of the seven", function()
    local c = d2({ saved = { scanWhenShown = true } })
    local values = { false, "compact", "lightBlue", "off", false, true, false }
    for i, label in ipairs(LABELS) do settingOf(c, label):SetValue(values[i]) end
    equal(stored(), "false/compact/lightBlue/off/false/false/false", "all changed")
    c.settingsDefaults(category(c).ID)
    equal(stored(), FIRST_RUN, "Defaults: every one back")
    noErrors(c, "defaults")
end)

test("D2 /tc opens the page, /tc help prints three lines; in combat one line, and the page opens after combat", function()
    local c = d2()
    equal(said(c, ""), "", "/tc prints nothing")
    equal(#c.settings.opened, 1, "/tc opens the page")
    equal(c.settings.opened[1].id, category(c).ID, "at the addon's category")
    equal(said(c, "help"), HELP_WITH_PAGE, "/tc help")
    equal(said(c, "whatever"), HELP_WITH_PAGE, "an unknown word prints the help")
    c.enterCombat()
    equal(said(c, ""), "TC: Settings open after combat.", "in combat: one line")
    equal(#c.settings.opened .. " " .. c.settings.blocked, "1 0", "nothing opened, nothing refused")
    said(c, "")
    c.leaveCombat()
    equal(#c.settings.opened, 2, "opened once after combat")
    c.enterCombat()
    c.leaveCombat()
    equal(#c.settings.opened, 2, "and not again")
    noErrors(c, "slash")
end)

test("D2 the funnel menu's last entry Settings… opens the page at Scan when shown; the auction window stays open", function()
    for _, opts in ipairs({ {}, { noMenuTemplates = true } }) do
        local o = { appearances = manySlots(), settings = true }
        for k, v in pairs(opts) do o[k] = v end
        local c, tabs = visitTwice(o)
        tabs[1].scripts.OnClick(tabs[1])
        local texts, choose = openMenu(c, funnelOf(c))
        equal(texts[#texts], "Settings…", "the last entry")
        if not opts.noMenuTemplates then equal(texts[#texts - 1], "-", "after a divider") end
        check(choose("Settings…"), "chosen")
        equal(#c.settings.opened, 1, "the page opens")
        equal(c.settings.opened[1].element, "Scan prices when tab opens", "scrolled to Appearances tab's setting")
        check(AuctionHouseFrame:IsShown(), "the auction window stays open")
        sentNothing(c, "settings from the funnel")
        noErrors(c, "settings from the funnel")
    end
end)

test("D2 the minimap's addon list: the .toc's entry opens the page, with the game's transmog icon", function()
    local c = d2()
    local entry = c.compartmentClick(repo)
    check(entry ~= nil, "an entry")
    equal(entry.func .. " " .. entry.icon, "TransmogChecker_OpenSettings lootroll-icon-transmog", "its function and icon")
    check(entry.called, "called")
    equal(#c.settings.opened, 1, "the page opens")
    noErrors(c, "compartment")
end)

test("D2 a client without the settings API: nothing raises, /tc prints the help, no Settings… entry, the addon-list entry prints the help", function()
    local c, tabs = visitTwice({ appearances = manySlots(), saved = { scanWhenShown = false } })
    tabs[1].scripts.OnClick(tabs[1])
    equal(said(c, ""), OLD_HELP, "/tc prints the help")
    equal(said(c, "help"), OLD_HELP, "/tc help too")
    local texts = openMenu(c, funnelOf(c))
    funnelOf(c):CloseMenu()
    equal(texts[#texts], "Scan prices when the tab opens", "no Settings… entry")
    local from = #c.printed
    check(c.compartmentClick(repo).called, "the addon-list entry")
    equal(plain(c.printed[from + 1] or ""), "TC: /tc lists these commands.", "prints the help")
    noErrors(c, "no settings API")
end)

test("D2 preview: nothing before the page shows; two samples from the tooltip's own lines, redrawn on each change", function()
    local c = d2()
    check(not find(c, function(w) return w.text == "Ivycloth Boots of the Eagle" end), "nothing built at load")
    said(c, "")
    check(not find(c, function(w) return w.text == "Ivycloth Boots of the Eagle" end), "nothing built on opening")
    local rows = page(c)
    equal(rows[1].extent, 140, "the preview row's height")
    local shown = previewTexts(c)
    -- i18n slice A: the samples lost the item's own two lines and the cut
    -- list (three other items of three), so the language row fits; slice D:
    -- one other item, so a Chinese or Korean sample fits
    equal(shown[1], "Ivycloth Boots of the Eagle\n \n[bag]Not collected | World Drop\n"
        .. "In your bags: equip it or sell it to a vendor to collect.\nLowest price 3 min ago | 41s 50c\n \n"
        .. "Other items using this appearance:\nIvycloth Boots of Intellect | World Drop", "Full, not collected")
    equal(shown[2], "Runecloth Boots\n \n[check]Collected", "Full, collected")
    local nc = previewLine(c, "|T")
    equal(table.concat(nc.textColor, ","), "1," .. 127 / 255 .. ",0", "Not collected in orange")
    TC.SetSetting("notCollectedColor", "lightBlue")
    nc = previewLine(c, "|T")
    equal(table.concat(nc.textColor, ","), 0x87 / 255 .. "," .. 0xAB / 255 .. ",1", "redrawn in light blue")
    TC.SetSetting("otherItems", "always")
    check(previewTexts(c)[2]:find("Other items using this appearance:", 1, true), "Always: the collected sample lists them")
    TC.SetSetting("lowestPrice", false)
    check(not previewTexts(c)[1]:find("Lowest price", 1, true), "no price line")
    settingOf(c, "Tooltip style"):SetValue("compact")
    shown = previewTexts(c)
    equal(shown[1], "Ivycloth Boots of the Eagle | Not collected +1 item\n"
        .. "[bag]In your bags: equip it or sell it to a vendor to collect.", "Compact, not collected")
    equal(shown[2], "Runecloth Boots | [check]Collected", "Compact, collected")
    settingOf(c, "Show collection status"):SetValue(false)
    shown = previewTexts(c)
    equal(shown[1] .. "\n" .. shown[2], "Ivycloth Boots of the Eagle\n"
        .. "Runecloth Boots", "Show off: the items' names only")
    check(GameTooltip.calls.SetOwner == nil and #GameTooltip.lines == 0, "GameTooltip not used")
    check(find(c, function(w) return w.text == "Preview: a sample item, not your collection" end), "the caption")
    local content = c.settings.frames[#c.settings.frames].frame.children[1]
    c.hideSettingsPage()
    check(content and not content.shown, "let go with the page")
    page(c)
    equal(#previewTexts(c), 2, "shown again on the next frame")
    sentNothing(c, "preview")
    equal(#c.auctionTouches, 0, "no auction house read")
    noErrors(c, "preview")
end)

-- fix D F1: Blizzard's own pattern (Nameplates.lua:556, Subtitles.lua:76).
-- The fake reads only the template's name, mixin and height from the XML.
test("D2 preview row: a template of the addon's XML with its mixin; no field of Blizzard's initializer written", function()
    local c = d2()
    local rows = page(c)
    local init = rows[1].init
    equal(init.frameTemplate, "TransmogCheckerPreviewTemplate", "the template")
    local template = c.templates.TransmogCheckerPreviewTemplate
    equal(template and template.height, 140, "its height, from the XML")
    equal(template and template.mixin, "TransmogCheckerPreviewMixin", "its mixin, from the XML")
    equal(rows[1].extent, 140, "the row's height is the template's")
    for _, key in ipairs({ "GetExtent", "InitFrame", "Resetter" }) do
        check(rawget(init, key) == init.own[key], key .. ": Blizzard's own, not written")
    end
    local mixin = rawget(_G, "TransmogCheckerPreviewMixin")
    check(type(mixin) == "table" and type(mixin.Init) == "function" and type(mixin.Release) == "function", "the mixin's Init and Release")
    check(table.concat(c.loaded, "|"):find("TC/Settings/TC_Settings.lua|TC/Settings/TC_Settings.xml", 1, true),
        "the mixin's file loads before the XML")
    noErrors(c, "template")
end)

-- fix D F4: All classes and the character's own class are both neutral.
test("D2 class filter: All classes and your own class light no mark and Reset keeps them; another class marks and Reset gives your own", function()
    local c = slotState({ saved = { class = "all" } })
    local S = state()
    local function at() local v = S.View() return v.classes.text .. "/" .. tostring(v.filtersChanged) end
    equal(at(), "All classes/false", "All classes remembered: no mark")
    -- slice G: the default Show is Not collected, so All is the other filter
    S.SetFilter("all")
    equal(at(), "All classes/true", "another filter: the mark")
    S.ResetFilters()
    equal(at() .. "/" .. S.View().filter, "All classes/false/Not collected", "Reset: the filter back, All classes kept")
    equal(TransmogCheckerDB.browser.class, "all", "and still saved as all")
    S.SelectClass(9)
    equal(at(), "Warlock/false", "your own class: no mark")
    S.SetFilter("collected")
    S.ResetFilters()
    equal(at(), "Warlock/false", "Reset keeps your own class")
    equal(TransmogCheckerDB.browser.class, "own", "saved as own")
    S.SelectClass(8)
    check(at():find("/true$"), "a single other class: the mark, got " .. at())
    equal(TransmogCheckerDB.browser.class, "own", "a single other class is saved as your own")
    S.ResetFilters()
    equal(at(), "Warlock/false", "Reset: your own class, no mark")
    S.SelectClass("all")
    local saved = TransmogCheckerDB.browser.class
    local d = boot({ saved = false, appearances = manySlots() })
    TransmogCheckerDB = { browser = { class = saved } }
    d.fire("ADDON_LOADED", "TransmogChecker")
    equal(saved .. " " .. TC.BrowserState.View().classes.text, "all All classes", "the saved value's meaning: the next session")
    sentNothing(c, "class filter")
    noErrors(c, "class filter")
    noErrors(d, "class filter, next session")
end)

test("D2 class choice: All classes is saved and kept the next visit and the next session; a single class and malformed values load as your own", function()
    local c, tabs = visitTwice({ appearances = manySlots(), saved = { scanWhenShown = false } })
    tabs[1].scripts.OnClick(tabs[1])
    local S = TC.BrowserState
    equal(TransmogCheckerDB.browser.class, "own", "the first run: your own class")
    S.SelectClass("all")
    equal(TransmogCheckerDB.browser.class, "all", "All classes saved")
    c.closeAuction()
    c.openAuction()
    tabs[1].scripts.OnClick(tabs[1])
    equal(S.View().classes.text, "All classes", "the next visit")
    local saved = {}
    for k, v in pairs(TransmogCheckerDB.browser) do saved[k] = v end
    local d = boot({ saved = false, appearances = manySlots() })
    TransmogCheckerDB = { browser = saved }
    d.fire("ADDON_LOADED", "TransmogChecker")
    equal(TC.BrowserState.View().classes.text, "All classes", "the next session")
    TC.BrowserState.SelectClass(8)
    equal(TransmogCheckerDB.browser.class, "own", "a single class is not kept")
    TC.BrowserState.Reset()
    equal(TC.BrowserState.View().classes.text, "Warlock", "the next visit: your own class")
    TC.BrowserState.SelectClass("all")
    TC.BrowserState.ResetFilters()
    -- fix D F4: Reset leaves All classes as it is (this asserted "own")
    equal(TransmogCheckerDB.browser.class, "all", "Reset filters: All classes kept and saved")
    TC.BrowserState.SelectClass(8)
    TC.BrowserState.ResetFilters()
    equal(TransmogCheckerDB.browser.class, "own", "Reset filters from another class: your own class saved")
    for _, value in ipairs({ 8, "ALL", true, "mage" }) do
        local e = boot({ saved = false })
        TransmogCheckerDB = { browser = { class = value } }
        e.fire("ADDON_LOADED", "TransmogChecker")
        equal(TransmogCheckerDB.browser.class, "own", tostring(value) .. ": saved as your own")
        equal(TC.BrowserState.View().classes.text, "Warlock", tostring(value) .. ": the view")
        noErrors(e, tostring(value))
    end
    sentNothing(c, "class")
    noErrors(c, "class")
    noErrors(d, "class, next session")
end)

test("D2 funnel art: the funnel from Media on the filter button's own plate, the mark where it was; the gear atlas when the file fails", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    equal(texturePath(funnel.icon), FUNNEL_FILE, "the funnel file")
    -- ledger (slice E, E2): the glyph is 20 square (was 16) and the
    -- template's plate gives way to the funnel's own (it stayed)
    equal(funnel.icon.width .. "x" .. funnel.icon.height .. " " .. funnel.icon.points[1].point, "20x20 CENTER", "20 square, centred")
    check(funnel.icon.calls.SetAtlas == nil, "no atlas on it")
    equal(funnel.Background.calls.SetAlpha and funnel.Background.calls.SetAlpha[1], 0, "the template's plate hidden")
    equal(funnel.text, "", "no text")
    local mark = markOf(c)
    equal(mark.points[1].point .. " " .. mark.points[1].relativePoint .. " " .. point(mark), "CENTER TOPRIGHT 2,-9", "the mark where it was")
    local d, t = visitTwice({ appearances = manySlots(), missingFiles = { [FUNNEL_FILE] = true } })
    t[1].scripts.OnClick(t[1])
    equal(funnelOf(d).icon.calls.SetAtlas[1], GEAR, "the gear when the file fails")
    noErrors(c, "funnel art")
    noErrors(d, "funnel fallback")
end)

-- Slice E, E1: the preview's lines never overlap. Each shown line of each
-- sample as { row, left extent, right extent, sample }: the left text's
-- width (its set width when it wraps), the right text's (0 when hidden).
local function previewRows(c)
    local frame = c.settings.frames[#c.settings.frames].frame
    local out = {}
    for _, sample in ipairs(frame.children[1].children) do
        if sample.kind == "Frame" and visible(sample) then
            for _, r in ipairs(sample.children) do
                if r.kind == "Frame" and visible(r) then
                    local left, right = r.children[1], r.children[2]
                    local lw = left:GetStringWidth()
                    if left.width and left.width > 0 then lw = math.min(lw, left.width) end
                    local rw = (right.shown and right.text and right.text ~= "") and right:GetStringWidth() or 0
                    out[#out + 1] = { row = r, left = lw, right = rw, sample = sample, text = plain(left.text or "") }
                end
            end
        end
    end
    return frame, out
end
-- Every shown line: its left text, a gap of 40 and its right text inside
-- its row, its row inside its sample, the samples side by side inside the
-- preview's row (width given, else unchecked).
local function noOverlap(c, what, rowWidth)
    local frame, rows = previewRows(c)
    check(#rows > 0, what .. ": lines shown")
    for _, r in ipairs(rows) do
        if r.right > 0 then
            check(r.left + 40 + r.right <= r.row.width, ("%s: %q: left %d, gap 40, right %d within %d"):format(what,
                r.text, r.left, r.right, r.row.width))
        else
            check(r.left <= r.row.width, what .. ": " .. r.text .. " within its row")
        end
        check(r.row.points[1].x + r.row.width <= r.sample.width - 8, what .. ": " .. r.text .. " inside its sample")
    end
    local samples = {}
    for _, s in ipairs(frame.children[1].children) do if s.kind == "Frame" and visible(s) then samples[#samples + 1] = s end end
    check(samples[1].points[1].x + samples[1].width < samples[2].points[1].x, what .. ": the samples apart")
    if rowWidth then
        check(samples[2].points[1].x + samples[2].width <= rowWidth, what .. ": inside the row of " .. rowWidth)
    end
end

test("E1 preview: in every style and colour the name and its right text never overlap; the sample widens for them", function()
    local c = d2()
    said(c, "")
    page(c)
    for _, style in ipairs({ "full", "compact" }) do
        for _, color in ipairs({ "orange", "lightBlue", "white" }) do
            for _, others in ipairs({ "notCollected", "always", "off" }) do
                TC.SetSetting("tooltipStyle", style)
                TC.SetSetting("notCollectedColor", color)
                TC.SetSetting("otherItems", others)
                noOverlap(c, style .. "/" .. color .. "/" .. others)
            end
        end
    end
    TC.SetSetting("otherItems", "notCollected")
    TC.SetSetting("tooltipStyle", "compact")
    local _, rows = previewRows(c)
    check(rows[1].sample.width > 150, "Compact: the first sample wider than its least 150 for its name line, got " .. rows[1].sample.width)
    equal(rows[1].left, ("Ivycloth Boots of the Eagle"):len() * 6, "the name on one line when there is room")
    noErrors(c, "preview overlap")
end)

test("E1 preview: in a narrow row the samples stay inside it and the name wraps before it would meet its right text", function()
    local c = d2()
    said(c, "")
    page(c)
    local frame = c.settings.frames[#c.settings.frames].frame
    frame:SetWidth(560)
    TC.SetSetting("tooltipStyle", "compact")
    noOverlap(c, "compact in 560", 560)
    local _, rows = previewRows(c)
    check(rows[1].row.height > 17, "the name wrapped: its line taller, got " .. rows[1].row.height)
    TC.SetSetting("tooltipStyle", "full")
    noOverlap(c, "full in 560", 560)
    noErrors(c, "narrow preview")
end)

-- The page fits the default Options panel without scrolling (client
-- 1.60.1.71037). The list's visible height: the panel's 724
-- (Blizzard_SettingsPanel.xml:5) less the category list's insets 76 and 46
-- (:61-62) and the container's 1 (:68) is 601; the scroll box starts 2 under
-- the 50 header and ends 2 past the bottom (Blizzard_SettingsList.xml:7,
-- Blizzard_SettingsList.lua:79-83): 601 - 52 + 2 = 551. The rest of the page:
-- the view's padding 10 + 10 and 9 between rows (Blizzard_SettingsList.lua:
-- 52-55; ScrollBoxStride.lua:46-62, ScrollBoxLinearView.lua:242), two headings
-- of 45 (Blizzard_SettingControls.xml:13) and eight controls of 26, the language among them (:108,
-- :122): 20 + 10 * 9 + 2 * 45 + 8 * 26 = 408. Left for the preview: 143.
local PREVIEW_BUDGET = 551 - 408
-- The row's width: the panel's 920 less the category list's 18 + 199
-- (Blizzard_SettingsPanel.xml:59-61), the 16 after it (:67) and the 22 on
-- the right (:69) is 665; the scroll box 15 out on the left and 20 in on the
-- right (Blizzard_SettingsList.lua:81-82) is 660; less the view's 25 of left
-- padding (:53): 635.
local ROW_WIDTH = 635
-- Each combination of the settings that change the preview, set in turn.
local function eachCombination(fn)
    for _, show in ipairs({ true, false }) do
        for _, style in ipairs({ "full", "compact" }) do
            for _, color in ipairs({ "orange", "lightBlue", "white" }) do
                for _, others in ipairs({ "notCollected", "always", "off" }) do
                    for _, price in ipairs({ true, false }) do
                        TC.SetSetting("tooltipShow", show)
                        TC.SetSetting("tooltipStyle", style)
                        TC.SetSetting("notCollectedColor", color)
                        TC.SetSetting("otherItems", others)
                        TC.SetSetting("lowestPrice", price)
                        fn(("%s/%s/%s/%s/price %s"):format(tostring(show), style, color, others, tostring(price)))
                    end
                end
            end
        end
    end
end
-- The shown page's preview: the preview frame, its shown samples and its
-- caption.
local function previewParts(c)
    local preview = c.settings.frames[#c.settings.frames].frame.children[1]
    local samples, caption = {}, nil
    for _, w in ipairs(preview.children) do
        if w.kind == "Frame" and visible(w) then samples[#samples + 1] = w end
        if w.kind == "FontString" then caption = w end
    end
    return preview, samples, caption
end
-- The page opened with its row at width.
local function previewAt(c, width)
    said(c, "")
    page(c)
    c.settings.frames[#c.settings.frames].frame:SetWidth(width)
    return previewParts(c)
end

test("G1 page fits: the preview row is within the page's budget and as tall as its tallest combination needs", function()
    local c = d2()
    local _, samples, caption = previewAt(c, ROW_WIDTH)
    local template = c.templates.TransmogCheckerPreviewTemplate
    check(template.height <= PREVIEW_BUDGET, ("the template's %d within the budget of %d"):format(template.height, PREVIEW_BUDGET))
    equal(page(c)[1].extent, template.height, "the row's height is the template's")
    local tallest, where = 0, nil
    eachCombination(function(what)
        local _, shown = previewParts(c)
        for _, s in ipairs(shown) do
            local bottom = -s.points[1].y + s.height
            if bottom > tallest then tallest, where = bottom, what end
        end
    end)
    equal(where, "true/full/orange/notCollected/price true", "the tallest: Full, other items shown, price on")
    -- i18n slice D: one other item; the template keeps 140 for the taller
    -- Chinese and Korean lines (test "i18n D preview")
    equal(tallest, 116, "the tallest combination in English")
    check(tallest <= template.height, "the template as tall as the tallest combination or taller")
    check(#samples == 2 and caption ~= nil, "two samples and the caption")
    noErrors(c, "page fits")
end)

test("G1 page fits: at the default row width no line of either sample wraps, in every combination", function()
    local c = d2()
    previewAt(c, ROW_WIDTH)
    eachCombination(function(what)
        local _, shown = previewParts(c)
        for _, s in ipairs(shown) do
            for _, r in ipairs(s.children) do
                if r.kind == "Frame" and visible(r) then
                    local left = r.children[1]
                    check(left.calls.SetWordWrap and left.calls.SetWordWrap[1] == false,
                        what .. ": " .. plain(left.text or "") .. " on one line")
                end
            end
        end
        noOverlap(c, what, ROW_WIDTH)
    end)
    noErrors(c, "no wrap")
end)

test("G1 page fits: the caption on one line under the shorter sample, inside the row, in every combination", function()
    local c = d2()
    local template = c.templates.TransmogCheckerPreviewTemplate
    previewAt(c, ROW_WIDTH)
    eachCombination(function(what)
        local _, shown, caption = previewParts(c)
        equal(caption.text, "Preview: a sample item, not your collection", what .. ": the caption")
        local shorter = shown[2].height <= shown[1].height and shown[2] or shown[1]
        local p = caption.points[1]
        check(#caption.points == 1 and p.point == "TOPLEFT" and p.relativeTo == shorter and p.relativePoint == "BOTTOMLEFT",
            what .. ": under the shorter sample, at its left")
        check(not (caption.width and caption.width > 0), what .. ": one line")
        local bottom = -shorter.points[1].y + shorter.height - p.y + caption:GetStringHeight()
        check(bottom <= template.height, ("%s: the caption's bottom %d inside the row's %d"):format(what, bottom, template.height))
        local right = shorter.points[1].x + caption:GetStringWidth()
        check(right <= ROW_WIDTH - 8, ("%s: the caption's right %d inside the row"):format(what, right))
    end)
    noErrors(c, "caption")
end)

-- i18n slice D: the preview lays out any script. On an English client set
-- to each of four languages (CJK and Hangul lines are taller in the fake,
-- Fake.lineHeight), in every combination: each line as tall as its texts
-- and stacked under the one before, the lines inside their sample, the
-- caption clear of both samples, everything inside the row's height.
local function rect(x, y, w, h) return { left = x, top = y, right = x + w, bottom = y + h } end
local function meets(a, b)
    return a.left < b.right and b.left < a.right and a.top < b.bottom and b.top < a.bottom
end
test("i18n D preview: in zhCN, koKR, ruRU and deDE no line overlaps another or leaves its sample, the caption overlaps nothing, the row fits", function()
    for _, code in ipairs({ "zhCN", "koKR", "ruRU", "deDE" }) do
        local c = d2({ locale = "enUS" })
        TC.SetLanguage(code)
        local preview, _, caption = previewAt(c, ROW_WIDTH)
        -- the client tells the preview its new size (the fake does not)
        preview.scripts.OnSizeChanged(preview)
        if code == "zhCN" then
            -- the samples come from the tooltip's own lines: its client texts in the chosen language
            local text = table.concat(previewTexts(c), "\n")
            check(text:find("未收集 | 世界掉落", 1, true) and text:find("使用此外观的其他物品：", 1, true)
                and not text:find("World Drop", 1, true) and not text:find("Other items", 1, true), "the preview in Chinese:\n" .. text)
        end
        local template = c.templates.TransmogCheckerPreviewTemplate
        eachCombination(function(combination)
            local what = code .. " " .. combination
            local _, shown = previewParts(c)
            local boxes = {}
            for i, sample in ipairs(shown) do
                local sp = sample.points[1]
                boxes[i] = rect(sp.x, -sp.y, sample.width, sample.height)
                check(boxes[i].bottom <= template.height, ("%s: sample %d's bottom %s inside the row's %d"):format(what, i,
                    tostring(boxes[i].bottom), template.height))
                local below = nil
                for _, r in ipairs(sample.children) do
                    if r.kind == "Frame" and visible(r) then
                        local left, right = r.children[1], r.children[2]
                        local text = plain(left.text or "")
                        local need = left:GetStringHeight()
                        if right.shown and right.text and right.text ~= "" then need = math.max(need, right:GetStringHeight()) end
                        check(r.height >= need, ("%s: %q: its line %s as tall as its text's %s"):format(what, text, tostring(r.height), tostring(need)))
                        local top = -r.points[1].y
                        if below then check(top >= below, ("%s: %q starts at %s, under the line before (%s)"):format(what, text, tostring(top), tostring(below))) end
                        below = top + r.height
                    end
                end
                check(below + 8 <= sample.height, what .. ": the last line inside its sample")
            end
            noOverlap(c, what, ROW_WIDTH)
            local p = caption.points[1]
            local anchor = p.relativeTo.points[1]
            local width = caption:GetStringWidth()
            if caption.width and caption.width > 0 then width = math.min(width, caption.width) end
            local box = rect(anchor.x + p.x, -anchor.y + p.relativeTo.height - p.y, width, caption:GetStringHeight())
            for i, b in ipairs(boxes) do check(not meets(box, b), what .. ": the caption clear of sample " .. i) end
            check(box.bottom <= template.height, ("%s: the caption's bottom %s inside the row's %d"):format(what, tostring(box.bottom), template.height))
            check(box.right <= ROW_WIDTH - 8, ("%s: the caption inside the row: %s to %s, width %s"):format(what, tostring(box.left), tostring(box.right), tostring(caption.width)))
        end)
        noErrors(c, code)
    end
end)

-- Slice E, E2: the template's plate art (a wide button's, MenuTemplates.xml:
-- 91, drawn 4 past each edge) gives way to a square plate of the funnel's
-- own size; the glyph is 20 square, centred; the mark stays.
test("E2 funnel: a square 30 plate of its own, the template's art hidden, the glyph 20 square and centred, the mark where it was", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    equal(funnel.width .. "x" .. funnel.height, "30x30", "the button square")
    equal(funnel.Background.calls.SetAlpha and funnel.Background.calls.SetAlpha[1], 0, "the template's plate art hidden")
    local plates = findAll(c, function(w)
        return w.kind == "Texture" and w.parent == funnel and w.layer == "BACKGROUND" and w.color ~= nil
    end)
    -- ledger (slice F, F2): the plate is now the square button art on the
    -- funnel's own textures; the plain one is the fallback
    check(#plates >= 1 or funnel.calls.SetNormalTexture ~= nil, "a plate of its own")
    for _, p in ipairs(plates) do
        local square = p.calls.SetAllPoints ~= nil or (#p.points == 2 and p.points[1].x == -p.points[2].x
            and p.points[1].y == -p.points[2].y)
        check(square, "the plate on the button, as square as it")
    end
    equal(funnel.icon.width .. "x" .. funnel.icon.height .. " " .. funnel.icon.points[1].point, "20x20 CENTER",
        "the glyph two thirds of the button, centred")
    equal(texturePath(funnel.icon), FUNNEL_FILE, "the funnel file")
    local mark = markOf(c)
    equal(mark.width .. " " .. mark.points[1].relativePoint .. " " .. point(mark), "22 TOPRIGHT 2,-9", "the mark where it was")
    noErrors(c, "square funnel")
end)

-- Slice F, F1: a row's label is GameFontNormal (Friz Quadrata 12) from the
-- row's x 37 to 85 left of its centre (Blizzard_SettingControls.lua:356-360),
-- about 195 wide in the default panel: 27 characters, the owner's screenshot
-- cutting at 29 to 31. Each label fits; each hover text opens with one
-- sentence that says what the setting does.
local LABEL_LIMIT = 27
local FIRST_SENTENCES = {
    ["Show collection status"] = "Adds lines to item tooltips that say whether the item's appearance is collected.",
    ["Other items with this look"] = "Lists the other items that give the same appearance.",
    ["Lowest auction price"] = "Shows the lowest auction price the Appearances tab has seen for this appearance since you logged in or reloaded.",
    ["Include grey & white items"] = "Also shows collection status on grey (Poor) and white (Common) items.",
    ["Scan prices when tab opens"] = "Scans the auction house for the selected slot each time the Appearances tab is shown.",
}
test("F1 labels: every label fits in 27 characters; each reworded setting's hover text opens with what it does", function()
    local c = d2()
    local seen = 0
    for _, r in ipairs(page(c)) do
        if r.name then
            check(#r.name <= LABEL_LIMIT, ("%q: %d characters, at most %d"):format(r.name, #r.name, LABEL_LIMIT))
            local first = FIRST_SENTENCES[r.name]
            if first then
                seen = seen + 1
                equal(r.tooltip:sub(1, #first), first, r.name .. ": the hover text's first sentence")
                local after = r.tooltip:sub(#first + 1, #first + 1)
                check(after == "" or after == " ", r.name .. ": the sentence ends there")
            end
        end
    end
    equal(seen, 5, "the five reworded settings on the page")
    noErrors(c, "labels")
end)

-- Slice F, F2: the plate is the game's square icon button art, the art of
-- the auction house's refresh button (RefreshButtonTemplate inherits
-- SquareIconButtonTemplate, Blizzard_AuctionHouseSharedTemplates.xml:100,
-- SharedUIPanelTemplates.xml:1332, IconButtonTemplate.xml:53-56), on
-- textures of the funnel's own; the glyph moves as that template's icon
-- does while pressed (IconButtonTemplate.lua:55-68: one left, one down).
local SQUARE_UP, SQUARE_DOWN = "Interface\\Buttons\\UI-SquareButton-Up", "Interface\\Buttons\\UI-SquareButton-Down"
local SQUARE_LIT = "Interface\\Buttons\\UI-Common-MouseHilight"
local function squareParts(funnel, c)
    local normal = funnel.calls.SetNormalTexture and funnel.calls.SetNormalTexture[1]
    local pushed = funnel.calls.SetPushedTexture and funnel.calls.SetPushedTexture[1]
    local lit = find(c, function(w) return w.kind == "Texture" and w.parent == funnel and w.layer == "HIGHLIGHT" and visible(w) end)
    local plain = findAll(c, function(w)
        return w.kind == "Texture" and w.parent == funnel and w.layer == "BACKGROUND" and w.color ~= nil
    end)
    return normal, pushed, lit, plain
end
test("F2 funnel: the game's square button art as its normal, pushed and hover plate; the glyph pressed down a pixel; the template's art hidden", function()
    local c, tabs = visitTwice({ appearances = manySlots() })
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    equal(funnel.width .. "x" .. funnel.height, "30x30", "square, its size")
    equal(funnel.Background.calls.SetAlpha and funnel.Background.calls.SetAlpha[1], 0, "the template's wide plate art hidden")
    local normal, pushed, lit, plain = squareParts(funnel, c)
    check(type(normal) == "table" and normal.parent == funnel, "normal: a texture of the funnel's own")
    check(type(pushed) == "table" and pushed.parent == funnel and pushed ~= normal, "pushed: another of its own")
    equal(normal and texturePath(normal), SQUARE_UP, "normal: the square button's raised art")
    equal(pushed and texturePath(pushed), SQUARE_DOWN, "pushed: its pressed art")
    equal(lit and texturePath(lit), SQUARE_LIT, "hover: the game's button highlight")
    equal(lit and lit.calls.SetBlendMode and lit.calls.SetBlendMode[1], "ADD", "the highlight added")
    equal(#plain, 0, "no plain plate")
    equal(funnel.icon.layer, "OVERLAY", "the glyph over the plate, as the template's icon (IconButtonTemplate.xml:24-29)")
    equal(funnel.icon.points[1].point .. " " .. point(funnel.icon), "CENTER 0,0", "the glyph centred")
    funnel.scripts.OnMouseDown(funnel)
    equal(point(funnel.icon), "-1,-1", "pressed: the glyph a pixel left and down")
    funnel.scripts.OnMouseUp(funnel)
    equal(point(funnel.icon), "0,0", "released: centred again")
    funnel:CloseMenu()
    equal(markOf(c).points[1].relativePoint .. " " .. point(markOf(c)), "TOPRIGHT 2,-9", "the mark where it was")
    noErrors(c, "square art")
end)

test("F2 funnel: while a filter differs the red mark alone says so; the highlight is never held, so hover still shows", function()
    local c, tabs = visitTwice({ appearances = manySlots(), saved = { scanWhenShown = false } })
    tabs[1].scripts.OnClick(tabs[1])
    local funnel = funnelOf(c)
    -- slice G: the default Show is Not collected, so Collected is a change
    check(funnelPick(c, "Collected"), "a filter changed")
    check(visible(markOf(c)), "the red mark")
    check(not funnel.highlightLocked, "no held highlight")
    noErrors(c, "no held highlight")
end)

test("F2 funnel: when any of the square button's files fails to load, the plain plate of before", function()
    for _, file in ipairs({ SQUARE_UP, SQUARE_DOWN, SQUARE_LIT }) do
        local c, tabs = visitTwice({ appearances = manySlots(), missingFiles = { [file] = true } })
        tabs[1].scripts.OnClick(tabs[1])
        local funnel = funnelOf(c)
        local normal, pushed, lit, plain = squareParts(funnel, c)
        check(normal == nil and pushed == nil, file .. " missing: no state art set")
        check(#plain >= 1, file .. " missing: the plain plate")
        check(lit and lit.color ~= nil and visible(lit), file .. " missing: the plain plate's hover")
        local stray = find(c, function(w)
            local path = w.kind == "Texture" and w.parent == funnel and texturePath(w)
            return (path == SQUARE_UP or path == SQUARE_DOWN or path == SQUARE_LIT) and visible(w)
        end)
        check(stray == nil, file .. " missing: none of the square art shows")
        equal(funnel.icon.width .. " " .. point(funnel.icon), "20 0,0", file .. " missing: the glyph as before")
        noErrors(c, file .. " missing")
    end
end)

end
sliceD2()

---------------------------------------------------------------- Slice E: the owner's third in-game pass

-- in a function of its own, called at once: the main chunk is at its limit of 200 locals
;(function()

-- E4: the Source menu lists a type only when the slot's list has it. A
-- slot's appearances, each with its sources' types (two sources each).
local function typedSlot(category, first, types)
    local list = {}
    for i, t in ipairs(types) do
        local id = first + i
        list[i] = { id = id, uiOrder = i, sources = { id * 10 + 1, id * 10 + 2 }, sourceTypes = t, category = category }
    end
    return list
end
local function headAndLegs(head, legs)
    local list = typedSlot(CAT.Head, 100, head)
    for _, a in ipairs(typedSlot(CAT.Legs, 200, legs)) do list[#list + 1] = a end
    return list
end
-- The Source menu's entries as the state answers them, the ticked marked.
local function sourceMenu()
    local out = {}
    for i, e in ipairs(TC.BrowserState.SourceEntries()) do out[i] = e.name .. (e.selected and "*" or "") end
    return table.concat(out, "|")
end

-- i18n slice D: the Source menu's names follow the chosen language
test("i18n D filter menu: the Source entries read the chosen language under another than the client's, the client's globals in its own", function()
    local function menu(locale, language, globals)
        local c = bootState({ locale = locale, appearances = headAndLegs({ { 2, 2 }, { 3, 3 }, { 2, 3 } }, { { 1, 4 } }),
            saved = { scanWhenShown = false } })
        TC.SetLanguage(language)
        for k, v in pairs(globals or {}) do _G[k] = v end
        TC.BrowserState.Refresh()
        noErrors(c, locale .. "/" .. language)
        return sourceMenu()
    end
    equal(menu("enUS", "deDE"), "Quest*|Händler*", "German: Vendor as Händler")
    equal(menu("enUS", "auto", { TRANSMOG_SOURCE_3 = "client vendor" }), "Quest*|client vendor*", "auto: the client's global")
    equal(menu("deDE", "deDE", { TRANSMOG_SOURCE_3 = "client vendor" }), "Quest*|client vendor*", "the client's own language chosen: its global")
end)

test("E4 Source menu: a slot whose appearances come from Quest and Vendor only lists Quest and Vendor", function()
    local c = bootState({ appearances = headAndLegs({ { 2, 2 }, { 3, 3 }, { 2, 3 } }, { { 1, 4 } }),
        saved = { scanWhenShown = false } })
    TC.BrowserState.Refresh()
    equal(sourceMenu(), "Quest*|Vendor*", "Head's types only, no Boss Drop, no Other")
    TC.BrowserState.SelectSlot("legs")
    equal(sourceMenu(), "Boss Drop*|World Drop*", "Legs' types")
    sentNothing(c, "source menu")
    noErrors(c, "source menu")
end)

test("E4 Source menu: a ticked-off type the new slot lacks stays listed so it can be ticked again", function()
    local c = bootState({ appearances = headAndLegs({ { 1, 4 } }, { { 2, 2 }, { 3, 3 } }),
        saved = { scanWhenShown = false } })
    local S = TC.BrowserState
    S.Refresh()
    S.SetSource(1, false)
    S.SelectSlot("legs")
    equal(sourceMenu(), "Boss Drop|Quest*|Vendor*", "Boss Drop unticked, listed though Legs has none")
    S.SetSource(1, true)
    equal(sourceMenu(), "Quest*|Vendor*", "ticked again, it goes")
    noErrors(c, "ticked off")
end)

-- a source type the client does not give yet (Nilable,
-- AppearanceSourceDocumentation.lua:21): unloaded[id] true for all of the
-- appearance's sources
local function withUnloaded(unloaded)
    local real = C_TransmogCollection.GetAppearanceSources
    C_TransmogCollection.GetAppearanceSources = function(id, ...)
        local r = real(id, ...)
        for _, s in ipairs(r or {}) do if unloaded[id] then s.sourceType = nil end end
        return r
    end
end

test("E4 Source menu: while a source type of the slot is unknown (nil), nothing is hidden", function()
    local c = bootState({ appearances = headAndLegs({ { 2, 2 }, { 3, 3 } }, {}), saved = { scanWhenShown = false } })
    withUnloaded({ [102] = true })
    TC.BrowserState.Refresh()
    equal(sourceMenu(), "Boss Drop*|Quest*|Vendor*|World Drop*|Achievement*|Profession*|Other*", "every entry")
    noErrors(c, "unknown type")
end)

test("E4 Source menu: while the slot's list is not final (Collections shown, narrowed), nothing is hidden", function()
    -- the Head appearances Collections filters out are Boss Drop; the visible ones World Drop
    local appearances = narrowedFixture()
    for _, a in ipairs(appearances) do
        if a.filteredOut then a.sourceTypes = { 1, 1, 1 } end
    end
    local c = narrowedState({ appearances = appearances })
    CollectionsJournal = { IsShown = function() return true end }
    local ok, err = pcall(function()
        TC.BrowserState.Refresh()
        equal(TC.BrowserState.View().count, "4 appearances", "the narrowed list")
        equal(sourceMenu(), "Boss Drop*|Quest*|Vendor*|World Drop*|Achievement*|Profession*|Other*", "every entry")
    end)
    CollectionsJournal = nil
    check(ok, tostring(err))
    noErrors(c, "not final")
end)

test("E4 Source menu: before the list is read nothing is hidden; types appear once known; the reads it costs", function()
    local c = bootState({ appearances = headAndLegs({ { 2, 2 }, { 3, 3 }, { 3, 3 } }, {}), saved = { scanWhenShown = false } })
    local S = TC.BrowserState
    local all = "Boss Drop*|Quest*|Vendor*|World Drop*|Achievement*|Profession*|Other*"
    equal(sourceMenu(), all, "no list yet: every entry")
    local unloaded = { [102] = true, [103] = true }
    withUnloaded(unloaded)
    S.Refresh()
    equal(sourceMenu(), all, "Vendor's types not given yet: every entry")
    unloaded[102], unloaded[103] = nil, nil
    S.Refresh()
    local base = c.sourcesCalls or 0
    equal(sourceMenu(), "Quest*|Vendor*", "once known, Quest and Vendor")
    -- the earlier openings stopped at the first unknown one, in the list's order (103 first)
    equal((c.sourcesCalls or 0) - base, 3, "the menu read each of the three once")
    for _ = 1, 5 do sourceMenu() end
    S.View()
    equal((c.sourcesCalls or 0) - base, 3, "later openings and redraws read nothing")
    noErrors(c, "types known")
end)

test("E4 Source menu: the funnel's Source submenu lists what the state answers, with and without Blizzard's menu", function()
    for _, opts in ipairs({ {}, { noMenuTemplates = true } }) do
        opts.appearances = headAndLegs({ { 2, 2 }, { 3, 3 } }, {})
        opts.saved = { scanWhenShown = false }
        local c, tabs = visitTwice(opts)
        tabs[1].scripts.OnClick(tabs[1])
        local funnel = funnelOf(c)
        local texts = openMenu(c, funnel)
        local names = {}
        if funnel.kind == "DropdownButton" then
            for _, e in ipairs(c.menuEntries()) do
                if e ~= "-" and e.text == "Source" then
                    for _, s in ipairs(e.submenu or {}) do names[#names + 1] = s.text end
                end
            end
            funnel:CloseMenu()
        else
            for _, text in ipairs(texts) do
                if text:find("Source: ", 1, true) then names[#names + 1] = text end
            end
            funnel.close()
        end
        local what = funnel.kind == "DropdownButton" and "Blizzard's menu" or "own list"
        equal(table.concat(names, "|"), funnel.kind == "DropdownButton" and "Quest|Vendor"
            or "[x] Source: Quest|[x] Source: Vendor", what)
        sentNothing(c, what)
        noErrors(c, what)
    end
end)

end)()

---------------------------------------------------------------- flyout: the item list's icon, the tiles' models (testpass 1)
;(function()
-- buyWhole with its two boots given icons (false: the client knows none).
local function iconWhole(icon, opts)
    opts = opts or {}
    opts.client = opts.client or {}
    opts.client.items = { [501] = { name = "Willow Boots", quality = 2, bindType = 2, subType = "Cloth", icon = icon },
        [601] = { name = "Ivy Boots", quality = 2, bindType = 2, subType = "Cloth", icon = 135602 } }
    return buyWhole(opts)
end

test("flyout icon: the list's head shows its first row's item icon in the auction house's icon border, and no model", function()
    local c = iconWhole(135501)
    local fly = itemListFrame(c)
    equal(TC.BrowserState.View().list.rows[1].itemID, 501, "the first row's item")
    check(fly.icon and visible(fly.icon), "the icon shown")
    equal(texturePath(fly.icon), 135501, "the first row's icon")
    equal(fly.icon.width .. "x" .. fly.icon.height, "28x28", "the icon's size")
    equal(fly.iconBorder.calls.SetAtlas and fly.iconBorder.calls.SetAtlas[1], "auctionhouse-itemicon-small-border", "the border")
    equal(fly.iconBorder.width .. "x" .. fly.iconBorder.height, "32x32", "the border's size")
    equal(#findAll(c, function(w) return w.kind == "DressUpModel" and under(w, fly) end), 0, "no model in the list")
    equal(fly.icon.scripts and fly.icon.scripts.OnEnter, nil, "nothing on hover")
    noErrors(c, "list icon")
end)

test("flyout icon: without an icon known, or without rows, the slot row's art for the slot; without that the question mark", function()
    local c = iconWhole(false)
    local fly = itemListFrame(c)
    equal(TC.BrowserState.View().list.rows[1].itemID, 501, "a first row")
    equal(fly.icon.calls.SetAtlas and fly.icon.calls.SetAtlas[1], "transmog-nav-slot-head", "icon not known: the slot's art")
    -- a found list with its icon, then a look not for sale
    c = iconWhole(135501)
    fly = itemListFrame(c)
    equal(texturePath(fly.icon), 135501, "the found list's icon")
    local textures = fly.icon.callCount.SetTexture
    c.ah.listings = {}
    c.click(c.frames[2].button)
    c.advance(10)
    c.click(c.frames[2].button)
    equal(TC.BrowserState.View().list.state, "not for sale", "nothing for sale")
    equal(fly.icon.callCount.SetTexture, textures, "no item icon without a row for sale")
    equal(fly.icon.calls.SetAtlas and fly.icon.calls.SetAtlas[1], "transmog-nav-slot-head", "no rows: the slot's art")
    c = iconWhole(false, { client = { noAtlases = { ["transmog-nav-slot-head"] = true } } })
    fly = itemListFrame(c)
    equal(texturePath(fly.icon), "Interface\\Icons\\INV_Misc_QuestionMark", "without the slot's art: the question mark")
    noErrors(c, "list icon fallback")
end)

test("tooltip price: the coins are marked up and spaced as the game's money formatter does", function()
    boot()
    local saved = CreateAtlasMarkup
    CreateAtlasMarkup = function(atlas, width, height, x, y)
        return ("|A:%s:%d:%d:%d:%d|a"):format(atlas, height or 0, width or 0, x or 0, y or 0)
    end
    local _, right = TC.Tooltip.Texts({ text = "Lowest price", color = "FFFFD100", money = TC.BrowserState.MoneyParts(10180) })
    CreateAtlasMarkup = saved
    equal(right, "1|A:coin-gold:14:14:2:0|a 1|A:coin-silver:14:14:2:0|a 80|A:coin-copper:14:14:2:0|a", "the price's text")
end)

-- Head appearances and six belts; every appearance has its own camera.
local function belts()
    local list = Fake.appearances(370, 5)
    for _, a in ipairs(Fake.appearances(6, 0, CAT.Waist, 7000)) do list[#list + 1] = a end
    return list
end
local function onWaist()
    local c, tabs = visitTwice({ appearances = belts() })
    C_TransmogCollection.GetAppearanceCameraID = function(id) return 100 + id % 7 end
    tabs[1].scripts.OnClick(tabs[1])
    local waist = find(c, function(w) return w.kind == "Button" and w.slot == "waist" and w.ring end)
    waist.scripts.OnClick(waist)
    return c, tileFrames(c)
end
test("flyout model: a piece the client dropped before the figure loaded is tried on again once it loads", function()
    local c, frames = onWaist()
    local tile = frames[2].model
    local piece = carried(tile)
    check(piece:find("^6=%d+$"), "a Waist piece on tile 2, got " .. piece)
    local camera = tile.uiCamera
    -- the client lost the piece put on before the figure was in
    tile.worn = {}
    local tries = #c.tryOn
    tile.scripts.OnModelLoaded(tile)
    equal(carried(tile), piece, "tile 2's piece after its figure loaded")
    equal(tile.uiCamera, camera, "tile 2's camera after its figure loaded")
    equal(#c.tryOn, tries + 1, "TryOn calls for the load")
    -- once: a later load (or a load the TryOn itself causes) tries nothing more
    tile.scripts.OnModelLoaded(tile)
    equal(#c.tryOn, tries + 1, "TryOn calls after a second load")
end)

test("flyout model: a placeholder's figure tries no piece on when it loads", function()
    local c, tabs = visitTwice({ appearances = Fake.appearances(370, 5) })
    c.ah.pageSize = 2
    for id = 1010, 1050, 10 do c.ah.listings[#c.ah.listings + 1] = listing("Item " .. (id * 10 + 1), id * 10 + 1, id) end
    tabs[1].scripts.OnClick(tabs[1])
    local frames = tileFrames(c)
    panelSweep(c)
    c.advance(0.26)
    local placeholder
    for _, frame in ipairs(frames) do
        if visible(frame.bar) and not placeholder then placeholder = frame.model end
    end
    check(placeholder, "a placeholder")
    local tries = #c.tryOn
    placeholder.scripts.OnModelLoaded(placeholder)
    equal(#c.tryOn, tries, "TryOn calls when a placeholder's figure loads")
end)

-- Every camera applied to a model, with the RefreshCamera calls before it.
local function watchCameras(model)
    local applied, apply = {}, Model_ApplyUICamera
    Model_ApplyUICamera = function(m, cameraID)
        if m == model then applied[#applied + 1] = { refreshed = m.callCount.RefreshCamera or 0 } end
        return apply(m, cameraID)
    end
    return applied
end

test("flyout model: a tile's camera is applied again, on a fresh view, on a size change and on load", function()
    local _, frames = onWaist()
    local model = frames[2].model
    local applied = watchCameras(model)
    check(model.scripts.OnSizeChanged, "the tile has OnSizeChanged")
    model.scripts.OnSizeChanged(model, 76, 82)
    equal(#applied, 1, "cameras applied on a size change")
    model.scripts.OnModelLoaded(model)
    equal(#applied, 2, "cameras applied on load")
    for i, a in ipairs(applied) do check(a.refreshed > 0, "RefreshCamera before camera " .. i) end
end)

test("flyout model: a reused tile resets its position, facing, pitch and roll before the next appearance", function()
    local c, frames = onWaist()
    local model = frames[1].model
    local belt = model.tcAppearance
    model.calls.SetPosition, model.calls.SetFacing, model.calls.SetPitch, model.calls.SetRoll = nil, nil, nil, nil
    -- the head appearances have no camera of their own
    local cameraOf = C_TransmogCollection.GetAppearanceCameraID
    C_TransmogCollection.GetAppearanceCameraID = function(id) if id < 7000 then return nil end return cameraOf(id) end
    local refreshed = model.callCount.RefreshCamera or 0
    local head = find(c, function(w) return w.kind == "Button" and w.slot == "head" and w.ring end)
    head.scripts.OnClick(head)
    check(model.tcAppearance ~= belt and model.tcAppearance < 7000, "tile 1 shows a head appearance")
    equal(table.concat(model.calls.SetPosition or {}, ","), "0,0,0", "the tile's position")
    equal(table.concat(model.calls.SetFacing or {}, ","), "0", "the tile's facing")
    equal(table.concat(model.calls.SetPitch or {}, ","), "0", "the tile's pitch")
    equal(table.concat(model.calls.SetRoll or {}, ","), "0", "the tile's roll")
    check((model.callCount.RefreshCamera or 0) > refreshed, "RefreshCamera on the next appearance")
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end)
end)()

---------------------------------------------------------------- i18n slice A: the locale table and the language setting

-- in a function of its own: the main chunk is at its limit of 200 locals
;(function()

-- A client with every file loaded and no saved table yet (a first run);
-- opts.locale is what GetLocale answers. fire: ADDON_LOADED now.
local function fresh(opts, fire)
    local o = { saved = false, settings = true }
    for k, v in pairs(opts or {}) do o[k] = v end
    local c = boot(o)
    if fire then c.fire("ADDON_LOADED", "TransmogChecker") end
    return c
end
-- A test language, registered as a locale file registers itself.
local function testLanguage(code, strings, plural)
    TC.Locales[code] = { name = "Test " .. code, strings = strings, plural = plural }
end

test("i18n fallback: an unknown code reads English; a registered language overrides its keys, English the rest; a missing key reads as itself", function()
    local c = fresh(nil, true)
    local L = TC.L
    equal(L.NOT_COLLECTED, "Not collected", "English by default")
    TC.SetLanguage("xxXX")
    equal(TC.Language(), "enUS", "a code with no file: English")
    equal(L.NOT_COLLECTED, "Not collected", "and its strings")
    testLanguage("tsTS", { NOT_COLLECTED = "Nicht gesammelt" })
    TC.SetLanguage("tsTS")
    equal(TC.Language(), "tsTS", "a registered code")
    equal(L.NOT_COLLECTED, "Nicht gesammelt", "its own string")
    equal(L.COLLECTED, "Collected", "a key it leaves out: English")
    equal(L.NO_SUCH_KEY, "NO_SUCH_KEY", "a key no language has: the key")
    noErrors(c, "fallback")
end)

test("i18n auto follows GetLocale, enGB and a code without a file read English; the saved language applies at ADDON_LOADED, before the page is built", function()
    local c = fresh({ locale = "tsTS" })
    testLanguage("tsTS", { NOT_COLLECTED = "Nicht gesammelt", SETTING_SHOW = "Sammelstatus" })
    c.fire("ADDON_LOADED", "TransmogChecker")
    equal(TransmogCheckerDB.language, "auto", "the first run: auto, stored")
    equal(TC.Language() .. "/" .. TC.L.NOT_COLLECTED, "tsTS/Nicht gesammelt", "auto: the game's language")
    local names = {}
    for _, r in ipairs(c.settingsPage(c.settings.addon[1].ID)) do names[#names + 1] = tostring(r.name) end
    check(table.concat(names, "|"):find("|Sammelstatus|", 1, true), "the page built in it: " .. table.concat(names, "|"))
    for _, code in ipairs({ "enGB", "xxXX" }) do
        c.locale = code
        equal(TC.Language() .. "/" .. TC.L.NOT_COLLECTED, "enUS/Not collected", code .. ": English")
    end
    local d = fresh({ locale = "enUS" })
    testLanguage("tsTS", { NOT_COLLECTED = "Nicht gesammelt" })
    TransmogCheckerDB = { language = "tsTS" }
    d.fire("ADDON_LOADED", "TransmogChecker")
    equal(TC.Language() .. "/" .. TC.L.NOT_COLLECTED, "tsTS/Nicht gesammelt", "a saved language over the game's")
    for _, value in ipairs({ "xxXX", 7, "" }) do
        local e = fresh()
        TransmogCheckerDB = { language = value }
        e.fire("ADDON_LOADED", "TransmogChecker")
        equal(TransmogCheckerDB.language, "auto", tostring(value) .. ": not a registered language, saved as auto")
        noErrors(e, tostring(value))
    end
    noErrors(c, "auto")
    noErrors(d, "saved")
end)

test("i18n Show filter: each English value 1.0.0 saved loads as its key, and a change is saved as a key", function()
    local cases = { { "All", "all", "All" }, { "Collected", "collected", "Collected" },
        { "Not collected", "notCollected", "Not collected" },
        -- nothing is pending in a new session: the default, as before
        { "Bought, not collected", "notCollected", "Not collected" } }
    for _, case in ipairs(cases) do
        local c = fresh()
        TransmogCheckerDB = { browser = { show = case[1] } }
        c.fire("ADDON_LOADED", "TransmogChecker")
        equal(TransmogCheckerDB.browser.show, case[2], case[1] .. ": saved as its key")
        equal(TC.BrowserState.View().filter, case[3], case[1] .. ": the Show choice's name")
        noErrors(c, case[1])
    end
    TC.BrowserState.SetFilter("all")
    equal(TransmogCheckerDB.browser.show .. "/" .. TC.BrowserState.View().filter, "all/All", "a change: the key saved, the name shown")
end)

test("i18n plurals: English's one and other; a language's own rule with three forms; an entry it lacks keeps English's rule", function()
    local c = fresh(nil, true)
    equal(TC.Plural("MORE_ITEMS", 1):format(1), "and 1 more item", "one")
    equal(TC.Plural("MORE_ITEMS", 0):format(0) .. "|" .. TC.Plural("MORE_ITEMS", 2):format(2), "and 0 more items|and 2 more items", "other")
    equal(TC.Plural("TOOLTIP_MORE_COUNT", 1):format(1) .. "|" .. TC.Plural("TOOLTIP_MORE_COUNT", 5):format(5), "+1 item|+5 items", "the tooltip's count")
    -- a Russian-style rule: one (1, 21, ...), few (2-4, 22-24, ...), many
    local function rule(n)
        local ten, hundred = n % 10, n % 100
        if ten == 1 and hundred ~= 11 then return "one" end
        if ten >= 2 and ten <= 4 and (hundred < 12 or hundred > 14) then return "few" end
        return "many"
    end
    testLanguage("tsTS", { COUNT_APPEARANCES = { one = "%d obraz", few = "%d obraza", many = "%d obrazov" } }, rule)
    TC.SetLanguage("tsTS")
    local out = {}
    for _, n in ipairs({ 1, 3, 5, 11, 21, 22 }) do out[#out + 1] = TC.Plural("COUNT_APPEARANCES", n):format(n) end
    equal(table.concat(out, "|"), "1 obraz|3 obraza|5 obrazov|11 obrazov|21 obraz|22 obraza", "three forms by the language's rule")
    equal(TC.Plural("MORE_ITEMS", 21):format(21), "and 21 more items", "an entry it lacks: English's forms by English's rule")
    noErrors(c, "plurals")
end)

test("i18n language setting: the page's dropdown lists Auto and each language by its own name; a change is stored and raises the game's reload prompt, nothing redrawn", function()
    local c = fresh()
    testLanguage("tsTS", { NOT_COLLECTED = "Nicht gesammelt" })
    TC.Locales.tsTS.name = "Testisch"
    c.fire("ADDON_LOADED", "TransmogChecker")
    local rows = c.settingsPage(c.settings.addon[1].ID)
    local language = rows[2]
    equal(language.kind .. ":" .. language.name, "dropdown:Language", "the row after the preview")
    equal(language.tooltip, TC.L.SETTING_LANGUAGE_TIP, "its tooltip from the locale table")
    local options = {}
    -- each language's flag left out (i18n flags: its own test)
    for i, o in ipairs(language.options) do options[i] = o.value .. "=" .. o.label:gsub("^|T.-|t ", "") end
    -- i18n slice C: English first, then the others by code, the shipped ten among them
    equal(table.concat(options, "|"), "auto=Auto (game language)|enUS=English|deDE=Deutsch|esES=Español (EU)"
        .. "|esMX=Español (AL)|frFR=Français|itIT=Italiano|koKR=한국어|ptBR=Português (Brasil)|ruRU=Русский"
        .. "|tsTS=Testisch|zhCN=简体中文|zhTW=繁體中文", "Auto, English, then each language by its name in the order of the codes")
    equal(language.value .. "/" .. language.init.data.setting:GetDefaultValue(), "auto/auto", "auto, also as the default")
    equal(#c.popups, 0, "no prompt yet")
    language.init.data.setting:SetValue("tsTS")
    equal(TransmogCheckerDB.language, "tsTS", "stored")
    equal(#c.popups, 1, "one prompt")
    local popup = c.popups[1]
    equal(popup.which, "TRANSMOGCHECKER_RELOAD", "the addon's dialog")
    equal(popup.dialog.text, "TransmogChecker's language changes when the interface reloads. Reload now?", "its text from the locale table")
    equal(popup.dialog.button1 .. "/" .. popup.dialog.button2, RELOADUI .. "/" .. LATER, "Blizzard's own button texts")
    equal(TC.L.NOT_COLLECTED, "Not collected", "nothing switches before the reload")
    popup.dialog.OnAccept()
    equal(c.reloads, 1, "Reload reloads the interface")
    language.init.data.setting:SetValue("tsTS")
    equal(#c.popups, 1, "the same value again: no second prompt")
    c.settingsDefaults(c.settings.addon[1].ID)
    equal(TransmogCheckerDB.language .. "/" .. #c.popups, "auto/2", "Defaults: auto, and the prompt")
    -- the next session reads the stored language
    local saved = TransmogCheckerDB
    saved.language = "tsTS"
    local d = fresh()
    testLanguage("tsTS", { NOT_COLLECTED = "Nicht gesammelt" })
    TransmogCheckerDB = saved
    d.fire("ADDON_LOADED", "TransmogChecker")
    equal(TC.BrowserState.Wording().notCollected, "Nicht gesammelt", "after the reload: the new language")
    sentNothing(c, "language")
    noErrors(c, "language")
    noErrors(d, "after the reload")
end)

-- The shipping files (the .toc's, but Libs/ and Locales/), read as text.
local function shippingFiles()
    local out = {}
    for line in io.lines(repo .. "/TransmogChecker.toc") do
        line = line:gsub("\r", "")
        if line ~= "" and line:sub(1, 2) ~= "##" and not line:find("^Libs/") and not line:find("^Locales/") then
            local file = assert(io.open(repo .. "/" .. line, "r"))
            out[#out + 1] = { path = line, text = file:read("*a") }
            file:close()
        end
    end
    return out
end
-- A Lua source's string literals ({ text, line }) and its code with every
-- comment and literal blanked (literals as ""), so patterns see code only.
local function luaParts(src)
    local literals, code, i, n = {}, {}, 1, #src
    local function lineAt(pos) local _, k = src:sub(1, pos):gsub("\n", "") return k + 1 end
    while i <= n do
        local c2 = src:sub(i, i + 1)
        local long = src:match("^%[(=*)%[", i)
        if c2 == "--" then
            local level = src:match("^%[(=*)%[", i + 2)
            local stop = level and select(2, src:find("]" .. level .. "]", i, true)) or (src:find("\n", i, true) or n + 1) - 1
            i = stop + 1
        elseif long then
            local close = "]" .. long .. "]"
            local first, last = src:find(close, i, true)
            literals[#literals + 1] = { text = src:sub(i + #long + 2, first - 1), line = lineAt(i) }
            code[#code + 1] = '""'
            i = last + 1
        elseif src:sub(i, i) == '"' or src:sub(i, i) == "'" then
            local quote, j, text = src:sub(i, i), i + 1, {}
            while src:sub(j, j) ~= quote do
                if src:sub(j, j) == "\\" then
                    text[#text + 1] = src:sub(j + 1, j + 1):gsub("n", "\n")
                    j = j + 2
                else
                    text[#text + 1] = src:sub(j, j)
                    j = j + 1
                end
            end
            literals[#literals + 1] = { text = table.concat(text), line = lineAt(i) }
            code[#code + 1] = quote .. table.concat(text) .. quote
            i = j + 1
        else
            code[#code + 1] = src:sub(i, i)
            i = i + 1
        end
    end
    return literals, table.concat(code)
end
-- The keys the code reads: L.KEY, L["KEY"], TC.Plural("KEY", ...) and a
-- data table's field <name>Key = "KEY".
local function keysUsed(code)
    local used = {}
    for _, pattern in ipairs({ "[^%w_]L%.([%u%d_]+)", "[^%w_]L%[%s*\"([%u%d_]+)\"%s*%]", "Plural%(%s*\"([%u%d_]+)\"",
        "%wKey%s*=%s*\"([%u%d_]+)\"",
        -- i18n slice D: the key a client text falls back to
        "ClientText%(%s*[^,]+,%s*\"([%u%d_]+)\"" }) do
        for key in code:gmatch(pattern) do used[key] = true end
    end
    return used
end

test("i18n keys: every key the code reads is in enUS.lua, and every key of enUS.lua is read", function()
    local c = fresh()
    local strings = TC.Locales.enUS.strings
    local used, missing, unused = {}, {}, {}
    for _, f in ipairs(shippingFiles()) do
        if f.path:find("%.lua$") then
            local _, code = luaParts(f.text)
            for key in pairs(keysUsed(code)) do
                used[key] = true
                if strings[key] == nil then missing[#missing + 1] = f.path .. ": " .. key end
            end
        end
    end
    for key in pairs(strings) do if not used[key] then unused[#unused + 1] = key end end
    table.sort(missing)
    table.sort(unused)
    equal(table.concat(missing, ", "), "", "keys read but not in enUS.lua")
    equal(table.concat(unused, ", "), "", "keys of enUS.lua nothing reads")
    noErrors(c, "keys")
end)

-- Literals that read as English but are not user-facing, by file: keep it short.
local NOT_USER_FACING = {
    -- Enum.TransmogCollectionType keys (TransmogSharedDocumentation.lua:6-40), named as the slots are
    ["TC/Browser/TC_Slots.lua"] = { Head = true, Shoulder = true, Back = true, Chest = true, Shirt = true,
        Tabard = true, Wrist = true, Hands = true, Waist = true, Legs = true, Feet = true },
    -- the same enum's key, and a developer error text that only reaches TC.BrowserState.lastError
    ["TC/Browser/TC_Appearances.lua"] = { Head = true, ["Collections is open"] = true },
    -- Enum.ItemBind's key (ItemConstantsDocumentation.lua:249-261), named as the source type is
    ["TC/Browser/TC_Check.lua"] = { Quest = true },
    -- the Show filter's values as 1.0.0 saved them, read once to migrate them to their keys
    ["TC/Browser/TC_BrowserState.lua"] = { ["All"] = true, ["Collected"] = true, ["Not collected"] = true,
        ["Bought, not collected"] = true },
}
-- i18n slice C: what the wider scan (a space and three letters) also finds
-- that is not user-facing, added to the lists above.
local function allow(path, texts)
    NOT_USER_FACING[path] = NOT_USER_FACING[path] or {}
    for _, text in ipairs(texts) do NOT_USER_FACING[path][text] = true end
end
-- the chat lines' tag, the addon's short name
allow("TransmogChecker.lua", { "|cFF9D9D9DTC:|r " })
allow("TC/Settings/TC_Settings.lua", { "|cFF9D9D9DTC:|r " })
-- /tc debug's output, a developer's
allow("TC/Tooltip/TC_Tooltip.lua", { "|cFF9D9D9DTC Debug:|r", "a line", "no line" })
-- the state's values (an outcome, a tile's strip, a check's state, a buy's
-- end), compared in code and never drawn
allow("TC/Browser/TC_Check.lua", { "could not check", "cannot be sold", "not for sale" })
allow("TC/Browser/TC_BrowserState.lua", { "not for sale", "could not check", "not checked", "cannot be sold", "no answer" })
allow("TC/Browser/TC_BrowserPanel.lua", { "not for sale", "no answer" })
allow("TC/Browser/TC_Buy.lua", { "not sent" })
-- developer texts: a failure's reason, which reaches only
-- TC.BrowserState.lastError (/dump) or a check's result.error, never drawn
allow("TC/Browser/TC_AuctionQueue.lua", { "C_AuctionHouse is missing", " is missing", "C_Timer.NewTicker or GetTime is missing",
    "the search was dropped by the client ", " times", "no answer within 5 seconds of the send",
    "no item key info within 5 seconds", "the search was dropped by the client for 5 seconds",
    "not ready to send for 5 seconds", "another browse was sent while ours was in flight",
    "browse failure (AUCTION_HOUSE_BROWSE_FAILURE)" })
allow("TC/Browser/TC_Appearances.lua", { "the class filter moved", "the class filter was not put back to ",
    "the class filter was refused", "the filter category was not put back to %d", ", nor on the next frame",
    "category %d: %d of %d listed with the filter category pointed away",
    "category %d: %d of %d listed; Collections is open" })
allow("TC/Browser/TC_Check.lua", { "no item of the appearance is known", "%d of %d items not looked up",
    "the browse for %s was cut off at %d pages" })
allow("TC/Browser/TC_Scan.lua", { "C_TransmogCollection.GetItemInfo is missing", "an Enum value of the scan filter is missing",
    "the scan was cut off at %d pages" })

test("i18n literals: no user-facing English text is left in the shipping Lua and XML outside Locales/", function()
    local c = fresh()
    -- every English text of the locale table, of two letters or more
    local english = {}
    for _, value in pairs(TC.Locales.enUS.strings) do
        for _, text in ipairs(type(value) == "table" and { value.one, value.other } or { value }) do
            if text:find("%a%a") then english[text] = true end
        end
    end
    local found = {}
    for _, f in ipairs(shippingFiles()) do
        local allowed = NOT_USER_FACING[f.path] or {}
        local literals = {}
        if f.path:find("%.lua$") then
            literals = luaParts(f.text)
        else
            -- an XML text attribute
            for text in f.text:gmatch('%stext="([^"]*)"') do literals[#literals + 1] = { text = text, line = 0 } end
        end
        for _, lit in ipairs(literals) do
            local text = lit.text
            -- a locale string, or a sentence: a capital, then two words or more
            local sentence = text:find("^%u%l*[%s,:]") and text:find("%a%a+[%s,:]+%a%a+")
            -- i18n slice C (QA A, 1): also any literal with a space and three letters or more
            local spaced = text:find(" ", 1, true) and select(2, text:gsub("%a", "")) >= 3
            if (english[text] or sentence or spaced) and not allowed[text] then
                found[#found + 1] = ("%s:%d %q"):format(f.path, lit.line, text)
            end
        end
    end
    equal(table.concat(found, "; "), "", "English literals")
    noErrors(c, "literals")
end)

end)()

---------------------------------------------------------------- i18n slice C: the ten language files

;(function()

-- The shipped languages besides English, in the .toc's order.
local CODES = { "deDE", "esES", "esMX", "frFR", "itIT", "koKR", "ptBR", "ruRU", "zhCN", "zhTW" }
-- F1's limit (slice F): a label of 27 columns of 6 (about 195 in the default panel)
local LABEL_LIMIT = 27
local function fresh(opts, fire)
    local o = { saved = false, settings = true }
    for k, v in pairs(opts or {}) do o[k] = v end
    local c = boot(o)
    if fire then c.fire("ADDON_LOADED", "TransmogChecker") end
    return c
end
local function readFile(path)
    local file = assert(io.open(repo .. "/" .. path, "rb"))
    local text = file:read("*a")
    file:close()
    return text
end
-- An entry's forms: a plural entry's by form name, else { text }.
local function formsOf(value)
    if type(value) == "table" then return value end
    return { text = value }
end
-- A text's placeholder types in order ("d,s"), and its escape counts.
local function placeholders(text)
    local out = {}
    for kind in (text:gsub("%%%%", "")):gmatch("%%[-+ #0]*%d*%.?%d*(%a)") do out[#out + 1] = kind end
    return table.concat(out, ",")
end
local ESCAPES = { { "colour", "|c%x%x%x%x%x%x%x%x" }, { "colour end", "|r" }, { "texture", "|T" }, { "texture end", "|t" },
    { "atlas", "|A" }, { "atlas end", "|a" }, { "newline", "\n" } }
local function escapes(text)
    local out = {}
    for _, e in ipairs(ESCAPES) do out[#out + 1] = e[1] .. "=" .. select(2, text:gsub(e[2], "")) end
    return table.concat(out, " ")
end
local function englishPlural(n) return n == 1 and "one" or "other" end
-- Every problem of every language file, by check, sorted.
local function problems(check)
    local c = fresh(nil, true)
    local english = TC.Locales.enUS.strings
    local out = {}
    for _, code in ipairs(CODES) do
        local locale = TC.Locales[code]
        if not locale then
            out[#out + 1] = code .. ": not loaded"
        else
            check(code, locale, english, out)
        end
    end
    noErrors(c, "language files")
    table.sort(out)
    return table.concat(out, "; ")
end

test("i18n C load: the .toc lists the ten after enUS.lua in the order of their codes; on auto each applies when the game runs in it", function()
    local listed, after = {}, false
    for line in io.lines(repo .. "/TransmogChecker.toc") do
        line = line:gsub("\r", "")
        local code = line:match("^Locales/(%a%a%u%u)%.lua$")
        if after and code then listed[#listed + 1] = code end
        if code == "enUS" then after = true end
    end
    equal(table.concat(listed, ","), table.concat(CODES, ","), "the language files after enUS.lua")
    for _, code in ipairs(CODES) do
        local c = fresh({ locale = code }, true)
        equal(TransmogCheckerDB.language .. "/" .. TC.Language(), "auto/" .. code, code .. ": auto, the game's language")
        equal(TC.L.NOT_COLLECTED, TC.Locales[code].strings.NOT_COLLECTED, code .. ": its strings")
        check(TC.L.NOT_COLLECTED ~= "Not collected", code .. ": not English")
        noErrors(c, code)
    end
end)

test("i18n C keys: each language file has enUS's keys exactly; a plural entry has every form its rule answers for 0 to 200", function()
    equal(problems(function(code, locale, english, out)
        for key, value in pairs(english) do
            local own = locale.strings[key]
            if own == nil then
                out[#out + 1] = code .. ": no " .. key
            elseif type(own) ~= type(value) then
                out[#out + 1] = code .. ": " .. key .. " is a " .. type(own) .. ", English's a " .. type(value)
            elseif type(own) == "table" then
                local rule = locale.plural or englishPlural
                for n = 0, 200 do
                    local form = rule(n)
                    if type(own[form]) ~= "string" then
                        out[#out + 1] = ("%s: %s has no %s form (for %d)"):format(code, key, tostring(form), n)
                        break
                    end
                end
            end
        end
        for key in pairs(locale.strings) do
            if english[key] == nil then out[#out + 1] = code .. ": " .. key .. " is not an English key" end
        end
        if type(locale.name) ~= "string" or locale.name == "" then out[#out + 1] = code .. ": no name" end
    end), "", "key problems")
end)

test("i18n C formats: per key, each form's placeholders equal English's in type and order, and its colour, texture and newline counts", function()
    equal(problems(function(code, locale, english, out)
        for key, value in pairs(english) do
            local own = locale.strings[key]
            -- English's forms share their placeholders; "other" stands for them
            local model = type(value) == "table" and value.other or value
            for form, text in pairs(type(own) == type(value) and formsOf(own) or {}) do
                if placeholders(text) ~= placeholders(model) then
                    out[#out + 1] = ("%s: %s.%s has %q, English %q"):format(code, key, form, placeholders(text), placeholders(model))
                end
                if escapes(text) ~= escapes(model) then
                    out[#out + 1] = ("%s: %s.%s escapes %s, English %s"):format(code, key, form, escapes(text), escapes(model))
                end
            end
        end
    end), "", "format problems")
end)

test("i18n C positional: no language file uses %1$s, which the harness's Lua 5.1 format cannot run", function()
    -- The game's format takes positional placeholders (Localization.lua:17
    -- uses %1$s), Lua 5.1's string.format raises "invalid option '%$'";
    -- none is used today, and one would need a format shim in fake_client.lua.
    equal(problems(function(code, locale, _, out)
        for key, value in pairs(locale.strings) do
            for form, text in pairs(formsOf(value)) do
                if type(text) == "string" and (text:gsub("%%%%", "")):find("%%%d+%$") then
                    out[#out + 1] = ("%s: %s.%s %q: positional placeholders do not run in the harness's Lua 5.1 format"):format(code, key, form, text)
                end
            end
        end
    end), "", "positional placeholders")
end)

-- Whether a text is UTF-8: each lead byte with its continuation bytes, no
-- overlong form, no surrogate, nothing past U+10FFFF.
local function utf8Valid(text)
    local i, n = 1, #text
    while i <= n do
        local b = text:byte(i)
        local count, low, high = 0, 0x80, 0xBF
        if b < 0x80 then count = 0
        elseif b >= 0xC2 and b <= 0xDF then count = 1
        elseif b >= 0xE0 and b <= 0xEF then
            count = 2
            if b == 0xE0 then low = 0xA0 elseif b == 0xED then high = 0x9F end
        elseif b >= 0xF0 and b <= 0xF4 then
            count = 3
            if b == 0xF0 then low = 0x90 elseif b == 0xF4 then high = 0x8F end
        else
            return false, i
        end
        for k = 1, count do
            local cont = text:byte(i + k)
            local lo, hi = k == 1 and low or 0x80, k == 1 and high or 0xBF
            if not cont or cont < lo or cont > hi then return false, i end
        end
        i = i + count + 1
    end
    return true
end

test("i18n C files: each language file is UTF-8 without a BOM and has no CR", function()
    local out = {}
    for _, code in ipairs({ "enUS", unpack(CODES) }) do
        local text = readFile("Locales/" .. code .. ".lua")
        local ok, at = utf8Valid(text)
        if not ok then out[#out + 1] = code .. ": not UTF-8 at byte " .. at end
        if text:sub(1, 3) == "\239\187\191" then out[#out + 1] = code .. ": a BOM" end
        if text:find("\r", 1, true) then out[#out + 1] = code .. ": a CR" end
    end
    equal(table.concat(out, "; "), "", "file problems")
end)

-- Widths by the fake's measure (fake_client.lua, columns: a character
-- once, a full-width CJK or Hangul character twice; 6 a column in a 12
-- point font, 5 in a 10 point one).
test("i18n C widths: in every language each settings row's label fits its row (F1's 27 columns of 6)", function()
    local out = {}
    for _, code in ipairs({ "enUS", unpack(CODES) }) do
        local c = fresh({ locale = code }, true)
        for _, r in ipairs(c.settingsPage(c.settings.addon[1].ID)) do
            if (r.kind == "checkbox" or r.kind == "dropdown") and Fake.columns(r.name) * 6 > LABEL_LIMIT * 6 then
                out[#out + 1] = ("%s %q: %d wide, the row has %d"):format(code, r.name, Fake.columns(r.name) * 6, LABEL_LIMIT * 6)
            end
        end
        noErrors(c, code)
    end
    equal(table.concat(out, "; "), "", "labels cut")
end)

-- i18n flags: a flag per language in the Language dropdown (Media/Flags/<code>.tga,
-- 64 x 32, uncompressed 32-bit with alpha, as Media/wheel.tga), drawn 24 x 12.
local FLAG_ESCAPE = "|TInterface\\AddOns\\TransmogChecker\\Media\\Flags\\%s:12:24|t "

test("i18n flags files: every registered language has its Media/Flags TGA, 32-bit, power-of-two 64 x 32", function()
    local c = fresh(nil, true)
    local codes = {}
    for code in pairs(TC.Locales) do codes[#codes + 1] = code end
    table.sort(codes)
    equal(table.concat(codes, ","), "deDE,enUS,esES,esMX,frFR,itIT,koKR,ptBR,ruRU,zhCN,zhTW", "the shipped languages")
    local out = {}
    for _, code in ipairs(codes) do
        local file = io.open(repo .. "/Media/Flags/" .. code .. ".tga", "rb")
        local data = file and file:read("*a")
        if file then file:close() end
        if not data then
            out[#out + 1] = code .. ": no file"
        else
            local b = function(i) return data:byte(i) end
            local width, height = b(13) + 256 * b(14), b(15) + 256 * b(16)
            local function pow2(n) return n > 0 and math.floor(math.log(n) / math.log(2) + 0.5) == math.log(n) / math.log(2) end
            local got = ("type %d, %d bpp, descriptor %d, %dx%d, %d bytes"):format(b(3), b(17), b(18), width, height, #data)
            if got ~= "type 2, 32 bpp, descriptor 8, 64x32, " .. (18 + 64 * 32 * 4) .. " bytes" or not (pow2(width) and pow2(height)) then
                out[#out + 1] = code .. ": " .. got
            end
        end
    end
    equal(table.concat(out, "; "), "", "flag files")
    noErrors(c, "flags")
end)

test("i18n flags dropdown: every language but Auto starts with its own flag, then its own name; choosing one stores it and prompts", function()
    local c = fresh(nil, true)
    local language = c.settingsPage(c.settings.addon[1].ID)[2]
    local out = {}
    for _, o in ipairs(language.options) do
        local want = o.value == "auto" and TC.L.LANGUAGE_AUTO or FLAG_ESCAPE:format(o.value) .. TC.Locales[o.value].name
        if o.label ~= want then out[#out + 1] = o.value .. "=" .. o.label end
    end
    equal(#language.options, 12, "Auto and the eleven")
    equal(table.concat(out, "; "), "", "entries")
    language.init.data.setting:SetValue("deDE")
    equal(TransmogCheckerDB.language .. "/" .. #c.popups, "deDE/1", "stored, and the reload prompt")
    noErrors(c, "flags dropdown")
end)

test("i18n flags label: the Language row reads Language in English, the local word and / Language in the others, within the row", function()
    local out = {}
    for _, code in ipairs({ "enUS", unpack(CODES) }) do
        local c = fresh({ locale = code }, true)
        local name = c.settingsPage(c.settings.addon[1].ID)[2].name
        local want = code == "enUS" and "Language" or TC.Locales[code].strings.SETTING_LANGUAGE .. " / Language"
        if name ~= want then out[#out + 1] = code .. ": " .. name end
        if Fake.columns(name) > LABEL_LIMIT then out[#out + 1] = code .. ": too wide" end
        noErrors(c, code)
    end
    equal(table.concat(out, "; "), "", "labels")
end)

test("i18n flags fake: a font string measures an inline texture as its stated width", function()
    local c = fresh(nil, true)
    local fs = CreateFrame("Frame"):CreateFontString()
    fs:SetText(FLAG_ESCAPE:format("deDE") .. "Deutsch")
    equal(fs:GetStringWidth(), 24 + 8 * 6, "24 for the flag, 6 for each of the space and Deutsch")
    fs:SetText("|TInterface\\Icons\\x:0|t ab")
    equal(fs:GetStringWidth(), 12 + 3 * 6, "a texture of the text's height: 12, as before")
    noErrors(c, "fake")
end)

-- The found row's Buy button, its row, and the row's price and count.
local function buyRow(c)
    local list = itemListFrame(c)
    local button = find(c, function(w) return w.kind == "Button" and w.text == TC.L.BUY and under(w, list) and visible(w) end)
    return button, button and button.parent
end
-- English's Buy: 40 wide (BUY_WIDTH), its text 18 (3 columns of 6): 22 of room.
local BUY_ROOM = 40 - 18

test("i18n C widths: in every language the item list's Buy fits its word, the count gives way and the price stays whole", function()
    local out = {}
    for _, code in ipairs({ "enUS", unpack(CODES) }) do
        local c = buyWhole({ client = { locale = code } })
        local button, row = buyRow(c)
        if not button then
            out[#out + 1] = code .. ": no Buy"
        else
            local need = math.max(40, button:GetTextWidth() + BUY_ROOM)
            if button.width < need then out[#out + 1] = ("%s %q: %d wide, needs %d"):format(code, button.text, button.width, need) end
            local p = row.price.points[1]
            if not (p and p.point == "RIGHT" and p.relativeTo == button and p.relativePoint == "LEFT") then
                out[#out + 1] = code .. ": the price is not beside Buy"
            end
            check(row.price.width == nil or row.price.width == 0, code .. ": the price has no width that cuts it")
            local count = (row.forSale.width or 0) > 0 and row.forSale.width or row.forSale:GetStringWidth()
            local right = 10 + button.width + 6 + row.price:GetStringWidth()
            if 2 + count + 6 > 212 - right then out[#out + 1] = code .. ": the count runs under the price" end
        end
        noErrors(c, code)
    end
    equal(table.concat(out, "; "), "", "Buy rows")
end)

test("i18n C Buy: English's button is as before (40 by 18, 10 in from the right, the price 6 left of it, the count uncut)", function()
    local c = buyWhole({ listed = 123456789 })
    local button, row = buyRow(c)
    check(button, "the row's Buy")
    local p = button.points[1]
    equal(("%dx%d %s %d,%d"):format(button.width, button.height, p.point, p.x, p.y), "40x18 TOPRIGHT -10,-18", "Buy's size and place")
    local q = row.price.points[1]
    equal(("%s %s %d"):format(q.point, q.relativePoint, q.x), "RIGHT LEFT -6", "the price beside it")
    equal(row.forSale.width or 0, 0, "the count uncut")
    equal(row.forSale.text, "x1", "the count")
    noErrors(c, "English Buy")
end)

test("i18n C Buy: a long word widens the button by what it needs over English's; the count gives way, the price does not", function()
    local word = "Sofortkauf jetzt"
    local c = buyWhole({ listed = 123456789, client = { beforeLoaded = function()
        TC.Locales.tsTS = { name = "Test", strings = { BUY = word } }
        TransmogCheckerDB.language = "tsTS"
    end } })
    equal(TC.Language(), "tsTS", "the test language")
    local button, row = buyRow(c)
    check(button, "the row's Buy")
    equal(button.width, #word * 6 + BUY_ROOM, "its text and English's room")
    equal(button.height .. " " .. button.points[1].x, "18 -10", "its height and its place")
    local priceWidth = row.price:GetStringWidth()
    check(priceWidth > 0 and (row.price.width or 0) == 0, "the price whole")
    local room = math.floor(212 - 2 - 6 - (10 + button.width + 6 + priceWidth))
    equal(row.forSale.width, math.max(room, 1), "the count cut before the price")
    equal(row.forSale.calls.SetWordWrap and row.forSale.calls.SetWordWrap[1], false, "on one line")
    noErrors(c, "long Buy")
end)

test("i18n C widths: in every language the auction house tab is as wide as its label needs", function()
    local out = {}
    for _, code in ipairs({ "enUS", unpack(CODES) }) do
        local c, tabs = visitTwice({ locale = code })
        local tab = tabs[1]
        equal(tab and tab.text, TC.L.TAB_APPEARANCES, code .. ": the tab's label")
        -- LibAHTab: PanelTemplates_TabResize(tab, 20, nil, 70), no maximum
        -- width (LibAHTab.lua:57, SharedUIPanelTemplates.lua:477-509)
        local need = math.max(Fake.columns(tab.text) * 6 + 20 + 20, 70)
        if tab.width < need then out[#out + 1] = ("%s %q: %d wide, needs %d"):format(code, tab.text, tab.width, need) end
        noErrors(c, code)
    end
    equal(table.concat(out, "; "), "", "tabs cut")
end)

-- The band dropdown's text room: from 8 in from its left to its arrow,
-- which ends 1 past its right edge (MenuTemplates.xml:15-25) and is as wide
-- as its atlas, 32 as the fake's GetAtlasInfo answers (the client's size is
-- unverified).
local function bandRoom(dropdown) return dropdown.width - 8 - 32 + 1 end
test("i18n widths: in every language the band dropdown fits All weapon types and All armor types", function()
    local out = {}
    for _, code in ipairs({ "enUS", unpack(CODES) }) do
        local c, tabs = visitTwice({ locale = code, appearances = manySlots() })
        tabs[1].scripts.OnClick(tabs[1])
        TC.BrowserState.SelectClass(1)
        local dropdown = selector(c, 157)
        local buttons = slotButtons(c)
        for _, at in ipairs({ { 1, TC.L.ALL_ARMOR_TYPES }, { 12, TC.L.ALL_WEAPON_TYPES } }) do
            buttons[at[1]].scripts.OnClick(buttons[at[1]])
            c.advance(1)
            check(visible(dropdown), code .. ": the dropdown on slot " .. at[1])
            equal(dropdown.text, at[2], code .. ": its text")
            local width = Fake.columns(dropdown.text) * 6
            if width > bandRoom(dropdown) then
                out[#out + 1] = ("%s %q: %d wide, the dropdown has %d"):format(code, dropdown.text, width, bandRoom(dropdown))
            end
        end
        noErrors(c, code)
    end
    equal(table.concat(out, "; "), "", "texts cut")
end)

test("i18n C widths: in every language the funnel's own list fits each entry; Blizzard's menu is given no maximum width", function()
    local out = {}
    for _, code in ipairs({ "enUS", unpack(CODES) }) do
        local c, tabs = visitTwice({ locale = code, noMenuTemplates = true, settings = true })
        tabs[1].scripts.OnClick(tabs[1])
        local funnel = funnelOf(c)
        openMenu(c, funnel)
        local entries = findAll(c, function(w) return w.kind == "Button" and w.parent == funnel.menu and visible(w) end)
        check(#entries >= 8, code .. ": the list's entries")
        for _, e in ipairs(entries) do
            -- MENU_PAD (8) each side, in an entry 8 narrower than the list
            if e:GetTextWidth() + 16 > e.width or e.width ~= funnel.menu.width - 8 then
                out[#out + 1] = ("%s %q: %d wide in %d"):format(code, e.text, e:GetTextWidth() + 16, e.width)
            end
        end
        check(funnel.menu.width >= 170, code .. ": at least the list's width")
        noErrors(c, code)
    end
    equal(table.concat(out, "; "), "", "entries cut")
    -- Blizzard's menu sizes itself to its entries unless given a maximum
    -- (Blizzard_Menu/Menu.lua:339, 1436-1459)
    check(not readFile("TC/Browser/TC_BrowserPanel.lua"):find("SetMaximumWidth", 1, true), "no maximum width set")
end)

-- i18n slice D: without RELOADUI and LATER the buttons read the locale
-- table's (they read ACCEPT and CANCEL before)
test("i18n C reload prompt: without RELOADUI and LATER its buttons read the locale table's Reload UI and Later", function()
    local c = fresh(nil, true)
    RELOADUI, LATER = nil, nil
    local rows = c.settingsPage(c.settings.addon[1].ID)
    rows[2].init.data.setting:SetValue("deDE")
    equal(#c.popups, 1, "the prompt")
    equal(c.popups[1].dialog.button1 .. "/" .. c.popups[1].dialog.button2, "Reload UI/Later", "the fallback texts")
    noErrors(c, "fallback buttons")
end)

test("i18n C Defaults: the Options panel's Defaults raises the reload prompt only when the language changes", function()
    local c = fresh(nil, true)
    local id = c.settings.addon[1].ID
    local setting = c.settingsPage(id)[2].init.data.setting
    c.settingsDefaults(id)
    equal(TransmogCheckerDB.language .. "/" .. #c.popups, "auto/0", "auto already: no prompt")
    setting:SetValue("ruRU")
    equal(#c.popups, 1, "a change: the prompt")
    c.settingsDefaults(id)
    equal(TransmogCheckerDB.language .. "/" .. #c.popups, "auto/2", "back to auto: the prompt")
    c.settingsDefaults(id)
    equal(TransmogCheckerDB.language .. "/" .. #c.popups, "auto/2", "auto again: no prompt")
    noErrors(c, "Defaults")
end)

end)()

---------------------------------------------------------------- Looks the client's list leaves out

-- Measured in game on 2026-12-02 (/tcprobe why, item 3291): Ancestral
-- Woollies (appearance 64241, source 157220), cloth legs, is in no list of
-- its category and in neither total, though its source says legs.
;(function()
local WOOLLIES, WOOLLIES_ITEM = 64241, 157220
-- Ten legs appearances (2001 to 2010, none collected, cloth "Item <id>"
-- items) and the Woollies, outside the list; more: further fixture entries.
local function outsideFixture(more, opts)
    local list = Fake.appearances(10, 0, CAT.Legs, 2000)
    list[#list + 1] = { id = WOOLLIES, uiOrder = 0, sources = { WOOLLIES_ITEM }, category = CAT.Legs,
        outsideList = true, classes = {} }
    for _, a in ipairs(more or {}) do list[#list + 1] = a end
    opts = opts or {}
    opts.appearances = list
    return opts
end
-- The state on legs, Show All, with listings { [itemID] = copper } up in
-- price order.
local function outsideState(prices, more, opts)
    local c = bootState(outsideFixture(more, opts))
    TC.BrowserState.Refresh()
    state().SelectSlot("legs")
    state().SetFilter("all")
    for itemID, copper in pairs(prices) do
        c.ah.listings[#c.ah.listings + 1] = listing("Item " .. itemID, itemID, copper)
    end
    table.sort(c.ah.listings, function(a, b) return a.minPrice < b.minPrice end)
    return c
end
local function hasTile(id)
    for _, tile in ipairs(state().View().tiles) do
        if tile.appearance and tile.appearance.id == id then return true end
    end
    return false
end
local function noMisuse(c)
    equal(#c.misuse, 0, "misuse of the fake: " .. table.concat(c.misuse, "; "))
end

test("unlisted: a look the scan finds that the client's list leaves out has a tile, priced, in price order, counted; Show follows the collected rule", function()
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [20021] = 500, [20031] = 100 })
    -- as measured: the list and the totals leave it out
    equal(#TC.Appearances.List("legs"), 10, "the client's list")
    -- the totals count the fixture's two hidden visuals, not the Woollies
    equal(C_TransmogCollection.GetCategoryTotal(CAT.Legs), 12, "the category total")
    equal(C_TransmogCollection.GetFilteredCategoryTotal(CAT.Legs), 12, "the filtered total")
    equal(hasTile(WOOLLIES), false, "no tile before a scan")
    sweep()
    c.advance(10)
    local v = state().View()
    equal(tileIDs(v), "2003,64241,2002", "for sale, cheapest first")
    equal(v.count, "3 appearances, 3 for sale", "the count")
    local tile = tileOf(WOOLLIES)
    equal(tile.strip, "price", "a price strip")
    equal(tile.price, "2s 72c", "its price")
    equal(tile.collected, false, "not collected")
    equal((TC.BrowserState.SessionPrice(WOOLLIES)), 272, "the item tooltip's lowest price")
    catalogue()
    state().SetFilter("all")
    equal(state().View().count, "11 appearances, 3 for sale", "All counts it")
    -- Not collected shows it, Collected does not
    state().SetForSaleOnly(true)
    state().SetFilter("notCollected")
    check(hasTile(WOOLLIES), "Not collected shows it")
    state().SetFilter("collected")
    equal(hasTile(WOOLLIES), false, "Collected does not")
    -- once collected, the reverse
    c.collectedSources[WOOLLIES_ITEM] = true
    state().Refresh()
    check(hasTile(WOOLLIES), "Collected shows it once collected")
    equal(tileOf(WOOLLIES).collected, true, "its tile says collected")
    state().SetFilter("notCollected")
    equal(hasTile(WOOLLIES), false, "Not collected hides it once collected")
    noMisuse(c)
end)

test("unlisted: Collections order puts the looks the list leaves out after the list, by id", function()
    local more = { { id = 64240, uiOrder = 0, sources = { 157210 }, category = CAT.Legs, outsideList = true, classes = {} } }
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [157210] = 900, [20011] = 50 }, more)
    sweep()
    c.advance(10)
    catalogue()
    state().SetFilter("all")
    state().SetSort("default")
    local out = {}
    for i, tile in ipairs(state().View().tiles) do out[i] = tile.appearance.id end
    equal(#out, 12, "the list and both looks")
    equal(out[11] .. "," .. out[12], "64240,64241", "the last two tiles")
    noMisuse(c)
end)

test("unlisted: a running scan's groups give the tile as they arrive", function()
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [20021] = 500, [20031] = 100 })
    c.ah.pageSize = 1
    state().ScanAgain()
    local seen = false
    for _ = 1, 40 do
        c.advance(0.1)
        if state().View().status:find("^Scanning") and hasTile(WOOLLIES) then seen = true end
    end
    check(seen, "the tile while the scan runs")
    check(state().View().status:find("^Scanned"), "the scan ended, got " .. state().View().status)
    check(hasTile(WOOLLIES), "the tile after it")
    noMisuse(c)
end)

test("unlisted: the armor type and the class filter narrow such looks by their items", function()
    local more = { { id = 64242, uiOrder = 0, sources = { 157230 }, category = CAT.Legs, outsideList = true, classes = {} } }
    local items = { [157230] = { name = "Leather Woollies", quality = 2, bindType = 2, subType = "Leather",
        classID = 4, subClassID = 2 } }
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [157230] = 300 }, more, { items = items })
    sweep()
    c.advance(10)
    state().SelectClass("all")
    equal(tileIDs(state().View()), "64241,64242", "both under All classes")
    state().SelectArmorType("Cloth")
    equal(tileIDs(state().View()), "64241", "Cloth keeps the cloth one")
    state().SelectArmorType("Leather")
    equal(tileIDs(state().View()), "64242", "Leather keeps the leather one")
    state().SelectArmorType(nil)
    state().SelectClass(9)
    equal(tileIDs(state().View()), "64241", "a Warlock wears no leather")
    state().SelectClass(11)
    equal(tileIDs(state().View()), "64241,64242", "a Druid wears both")
    noMisuse(c)
end)

test("unlisted: on a weapon slot such a look counts under its own weapon type only", function()
    local list = everyWeapon()
    list[#list + 1] = { id = 64300, uiOrder = 0, sources = { 643001 }, category = CAT.Dagger, outsideList = true, classes = {} }
    list[#list + 1] = { id = 64301, uiOrder = 0, sources = { 643011 }, category = CAT.OneHSword, outsideList = true, classes = {} }
    local c = slotState({ appearances = list })
    c.ah.listings = { listing("Item 643001", 643001, 100), listing("Item 643011", 643011, 200),
        listing("Item 16021", 16021, 300) }
    state().SetFilter("all")
    state().SelectClass("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    sweep()
    c.advance(10)
    equal(tileIDs(state().View()), "64300,64301,1602", "all weapon types, cheapest first")
    state().SelectWeaponType(CAT.Dagger)
    equal(tileIDs(state().View()), "64300,1602", "Daggers: the dagger and the listed dagger")
    state().SelectWeaponType(CAT.OneHSword)
    equal(tileIDs(state().View()), "64301", "One-Handed Swords: the sword only")
    state().SelectWeaponType(CAT.Staff)
    equal(#state().View().tiles, 0, "Staves: neither")
    -- Collections order under one weapon type: after that type's list
    state().SelectWeaponType(CAT.Dagger)
    catalogue()
    state().SetFilter("all")
    state().SetSort("default")
    local tiles = state().View().tiles
    equal(tiles[#tiles].appearance.id, 64300, "the dagger last among the daggers")
    -- a Warlock's weapon types (daggers, no one-handed axes)
    state().SelectWeaponType(nil)
    state().SelectClass(9)
    check(hasTile(64300), "the dagger under the Warlock's types")
    noMisuse(c)
end)

test("unlisted: another slot's look, a hidden visual or no source info gives no tile and no error", function()
    local more = {
        { id = 64250, uiOrder = 0, sources = { 157250 }, category = CAT.Feet, outsideList = true, classes = {} },
        { id = 64251, uiOrder = 0, sources = { 157260 }, category = CAT.Legs, outsideList = true, hide = true, classes = {} },
    }
    local c = outsideState({ [157250] = 100, [157260] = 200, [20021] = 300 }, more)
    local ok, err = pcall(function()
        sweep()
        c.advance(10)
    end)
    check(ok, "no error: " .. tostring(err))
    local v = state().View()
    equal(tileIDs(v), "2002", "the listed look only")
    equal(v.count, "1 appearance, 1 for sale", "the count")
    noMisuse(c)
    -- GetSourceInfo answers nothing: the Woollies get no tile either
    c = outsideState({ [WOOLLIES_ITEM] = 272, [20021] = 300 }, nil, { sourceInfoNil = true })
    ok, err = pcall(function()
        sweep()
        c.advance(10)
    end)
    check(ok, "no error without source info: " .. tostring(err))
    equal(tileIDs(state().View()), "2002", "no source info: the listed look only")
    noMisuse(c)
end)

test("unlisted: a later finished scan that no longer finds the look takes its tile away", function()
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [20021] = 300 })
    sweep()
    c.advance(10)
    check(hasTile(WOOLLIES), "the tile after the first scan")
    for i = #c.ah.listings, 1, -1 do
        if c.ah.listings[i].itemID == WOOLLIES_ITEM then table.remove(c.ah.listings, i) end
    end
    state().ScanAgain()
    c.advance(0.1)
    check(hasTile(WOOLLIES), "kept while the new scan runs")
    c.advance(10)
    check(state().View().status:find("^Scanned"), "the second scan ended, got " .. state().View().status)
    equal(hasTile(WOOLLIES), false, "no tile after the second scan")
    catalogue()
    state().SetFilter("all")
    equal(state().View().count, "10 appearances, 1 for sale", "the list alone")
    noMisuse(c)
end)

test("unlisted: with GetAppearanceSources answering nil for it, the tile's model, tooltip, Source filter, click and item list use its own sources", function()
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [20021] = 300 })
    c.appearanceOfSource[WOOLLIES_ITEM][1].sourcesNil = true
    sweep()
    c.advance(10)
    local tile = tileOf(WOOLLIES)
    check(tile, "a tile")
    equal(C_TransmogCollection.GetAppearanceSources(WOOLLIES, CAT.Legs, { slotID = 7, type = 0, modification = 0 }),
        nil, "the category's sources answer nil")
    equal(TC.Appearances.DisplaySource(tile.appearance), WOOLLIES_ITEM, "the model's source")
    local tip = stateTip(tile.appearance)
    check(tip:find("^Item 157220"), "the tooltip heads with its item, got\n" .. tip)
    check(tip:find("Lowest price | 2s 72c", 1, true), "its price, got\n" .. tip)
    -- the Source filter reads its source type (4) through GetSourceInfo
    state().SetSource(4, false)
    equal(hasTile(WOOLLIES), false, "its source type unticked hides it")
    state().SetSource(4, true)
    check(hasTile(WOOLLIES), "ticked again shows it")
    -- a click opens its item list from the scan
    click(tileOf(WOOLLIES))
    local list = state().View().list
    check(list, "the item list")
    equal(list.state, "found", "found by the scan")
    equal(list.rows[1].name, "Item 157220", "its item")
    equal(list.rows[1].itemID, WOOLLIES_ITEM, "its item id")
    -- Check again reads the auction house for its items
    local sends = #c.ah.sends
    state().CheckAgain()
    c.advance(10)
    check(#c.ah.sends > sends, "the check browsed")
    list = state().View().list
    equal(list.state, "found", "found by the check")
    equal(list.rows[1].name, "Item 157220", "its item after the check")
    equal(tileOf(WOOLLIES).price, "2s 72c", "the tile's price after the check")
    noMisuse(c)
end)

test("unlisted: a failed rescan on a slot with a kept scan adds no look the kept scan did not find", function()
    local c = outsideState({ [20021] = 500, [20031] = 600, [20041] = 700 })
    state().ScanAgain()
    c.advance(10)
    check(state().View().status:find("^Scanned"), "the first scan ended, got " .. state().View().status)
    table.insert(c.ah.listings, 1, listing("Item " .. WOOLLIES_ITEM, WOOLLIES_ITEM, 272))
    c.ah.pageSize = 1
    state().ScanAgain()
    c.advance(0.6)
    c.ah.fail = true
    c.advance(10)
    check(not state().View().status:find("^Scanned"), "the rescan failed, got " .. state().View().status)
    -- the tiles show the kept scan, which did not find the Woollies
    equal(hasTile(WOOLLIES), false, "no tile from the failed rescan")
    equal(tileOf(2002).price, "5s", "a listed look keeps the kept scan's price")
    noMisuse(c)
end)

test("unlisted: a raise for one look's source info leaves out that look only", function()
    local more = { { id = 64242, uiOrder = 0, sources = { 157230 }, category = CAT.Legs, outsideList = true, classes = {} } }
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [157230] = 300, [20021] = 500 }, more)
    local info = C_TransmogCollection.GetSourceInfo
    C_TransmogCollection.GetSourceInfo = function(s) if s == 157230 then error("boom") end return info(s) end
    local ok, err = pcall(function()
        sweep()
        c.advance(10)
    end)
    C_TransmogCollection.GetSourceInfo = info
    check(ok, "no error: " .. tostring(err))
    check(hasTile(WOOLLIES), "the Woollies keep their tile")
    equal(hasTile(64242), false, "the look whose source info raised has none")
    noMisuse(c)
end)

test("unlisted: a look whose source info answers nothing at first gets its tile once it answers", function()
    local more = { { id = 64242, uiOrder = 0, sources = { 157230 }, category = CAT.Legs, outsideList = true, classes = {} } }
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [157230] = 300, [20021] = 500 }, more)
    local info, late = C_TransmogCollection.GetSourceInfo, true
    C_TransmogCollection.GetSourceInfo = function(s) if s == 157230 and late then return nil end return info(s) end
    local ok, err = pcall(function()
        sweep()
        c.advance(10)
    end)
    check(ok, "no error: " .. tostring(err))
    equal(hasTile(64242), false, "no tile while its source info answers nothing")
    late = false
    state().Refresh()
    C_TransmogCollection.GetSourceInfo = info
    check(hasTile(64242), "the tile once its source info answers")
    noMisuse(c)
end)

test("unlisted: Search typed before a scan that fails finds the look the scan found, without retyping", function()
    local items = { [WOOLLIES_ITEM] = { name = "Ancestral Woollies", quality = 2, bindType = 2, subType = "Cloth",
        classID = 4, subClassID = 1, load = 1 } }
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [20021] = 500, [20031] = 600, [20041] = 700 }, nil, { items = items })
    state().SetSearch("anc")
    c.ah.pageSize = 1
    state().ScanAgain()
    c.advance(0.6)
    c.ah.fail = true
    c.advance(10)
    check(not state().View().status:find("^Scanned"), "the scan failed, got " .. state().View().status)
    c.advance(5)
    check(hasTile(WOOLLIES), "Search finds the failed scan's look")
    noMisuse(c)
end)

test("unlisted: a Refresh that changed nothing tells nobody and keeps the look's table, read once each", function()
    local c = outsideState({ [WOOLLIES_ITEM] = 272, [20021] = 500 })
    sweep()
    c.advance(10)
    local before = tileOf(WOOLLIES).appearance
    TC.Appearances.ItemIDs(before)
    state().Refresh()
    local changes = c.changes
    local TCol = C_TransmogCollection
    local has, asked = TCol.PlayerHasTransmogItemModifiedAppearance, 0
    TCol.PlayerHasTransmogItemModifiedAppearance = function(s)
        if s == WOOLLIES_ITEM then asked = asked + 1 end
        return has(s)
    end
    local told = state().Refresh()
    TCol.PlayerHasTransmogItemModifiedAppearance = has
    equal(told, false, "a Refresh that changed nothing answers false")
    equal(c.changes, changes, "no notify")
    equal(asked, 1, "its collected read once in the Refresh")
    check(tileOf(WOOLLIES).appearance == before, "the same appearance table after a Refresh")
    noMisuse(c)
end)

test("unlisted: a scan of many pages reads each look's sources once", function()
    local more, prices, sources = {}, { [20021] = 50 }, {}
    for i = 1, 40 do
        local id, source = 70000 + i, 700000 + i
        more[#more + 1] = { id = id, uiOrder = 0, sources = { source }, category = CAT.Legs, outsideList = true, classes = {} }
        prices[source], sources[source] = 100 + i, 0
    end
    local c = outsideState(prices, more)
    c.ah.pageSize = 2
    local TCol = C_TransmogCollection
    local info = TCol.GetSourceInfo
    TCol.GetSourceInfo = function(s)
        if sources[s] then sources[s] = sources[s] + 1 end
        return info(s)
    end
    sweep()
    c.advance(60)
    TCol.GetSourceInfo = info
    check(state().View().status:find("^Scanned"), "the scan ended, got " .. state().View().status)
    catalogue()
    state().SetFilter("all")
    equal(state().View().count, "50 appearances, 41 for sale", "every look")
    local most = 0
    for _, n in pairs(sources) do most = math.max(most, n) end
    -- once for its category, once for its items (kept on its table)
    check(most <= 2, "at most two source info reads per look, got " .. most)
    noMisuse(c)
end)

test("unlisted: a one-hand weapon the off hand lists gets an off-hand tile", function()
    local list = everyWeapon()
    list[#list + 1] = { id = 64300, uiOrder = 0, sources = { 643001 }, category = CAT.Dagger, outsideList = true, classes = {} }
    local c = slotState({ appearances = list, categoryInfo = offhandFlags() })
    c.ah.listings = { listing("Item 643001", 643001, 100), listing("Item 18021", 18021, 300) }
    state().SetFilter("all")
    state().SelectClass("all")
    state().SelectSlot("offhand")
    c.advance(1)
    sweep()
    c.advance(10)
    check(hasTile(64300), "the dagger in the off hand, got " .. tileIDs(state().View()))
    state().SelectWeaponType(CAT.Dagger)
    check(hasTile(64300), "under Daggers")
    state().SelectWeaponType(CAT.Shield)
    equal(hasTile(64300), false, "not under Shields")
    -- no noMisuse: the fake takes one-hand categories at the main hand's
    -- location only, which the off hand's own list read already breaks
end)

-- In game the looks the list leaves out answered camera 0 (and drew small);
-- Appearances.Camera, which every tile frames with, picks another.
local function unlistedCamera(a)
    return TC.Appearances.Camera(a)
end
local function cameraState(more, opts)
    opts = opts or {}
    local c = bootState(outsideFixture(more, opts))
    TC.BrowserState.Refresh()
    state().SelectSlot("legs")
    return c
end
local function legAppearance(id)
    for _, a in ipairs(TC.Appearances.List("legs")) do if a.id == id then return a end end
    return { id = id, slot = "legs", category = CAT.Legs, categories = {} }
end

test("camera: a listed look keeps its own camera", function()
    local c = cameraState(nil, { sourceCameras = { [20011] = 777 } })
    equal(unlistedCamera(legAppearance(2001)), 486, "own camera")
    noMisuse(c)
end)

test("camera: a look the list leaves out takes its source's camera", function()
    local c = cameraState(nil, { sourceCameras = { [WOOLLIES_ITEM] = 777 } })
    equal(unlistedCamera(legAppearance(WOOLLIES)), 777, "source camera")
    noMisuse(c)
end)

test("camera: a source that answers 0, or no such function, gives a listed look's camera of the slot", function()
    for _, way in ipairs({ "answers 0", "missing" }) do
        local c = cameraState(nil, { noCameraBySource = way == "missing" })
        equal(unlistedCamera(legAppearance(WOOLLIES)), 486, way .. ": the listed look's camera")
        noMisuse(c)
    end
end)

test("camera: nothing answers, the look's own answer stays; a raise gives no error", function()
    local c = cameraState(nil, { noCameraBySource = true, noList = true })
    equal(unlistedCamera(legAppearance(WOOLLIES)), 0, "own answer 0")
    local ids = C_TransmogCollection.GetAppearanceCameraIDBySource
    C_TransmogCollection.GetAppearanceCameraIDBySource = function() error("fake: raised") end
    C_TransmogCollection.GetAppearanceCameraID = function() error("fake: raised") end
    equal(unlistedCamera(legAppearance(WOOLLIES)), nil, "a raise gives nothing")
    C_TransmogCollection.GetAppearanceCameraIDBySource = ids
end)

test("camera: on a weapon slot an unlisted look takes a camera of its own category, not another weapon type's", function()
    local list = everyWeapon()
    for _, a in ipairs(list) do
        if a.category == CAT.Dagger then a.camera = 1600 elseif a.category == CAT.OneHSword then a.camera = 1400 end
    end
    list[#list + 1] = { id = 64300, uiOrder = 0, sources = { 643001 }, category = CAT.Dagger, outsideList = true, classes = {} }
    list[#list + 1] = { id = 64301, uiOrder = 0, sources = { 643011 }, category = CAT.OneHSword, outsideList = true, classes = {} }
    local c = slotState({ appearances = list })
    state().SelectSlot("mainhand")
    local function weapon(id, category)
        return { id = id, slot = "mainhand", category = category, categories = {} }
    end
    equal(TC.Appearances.Camera(weapon(64300, CAT.Dagger)), 1600, "the dagger's camera")
    equal(TC.Appearances.Camera(weapon(64301, CAT.OneHSword)), 1400, "the sword's camera")
    noMisuse(c)
end)

---------------------------------------------------------------- Ctrl-click on a tile

-- A click on a tile with the DRESSUP modifier previews its look through
-- DressUpCollectionAppearance (DressUpFrames.lua:110) and does nothing else.
local function noOtherEffect(c, sends, what)
    c.advance(10)
    equal(#c.ah.sends, sends, what .. ": no check or search sent")
    equal(state().View().list, nil, what .. ": no flyout")
    equal(state().View().tiles[1].strip, nil, what .. ": nothing checked")
end

test("dress-up: Ctrl on a listed tile previews its display source with its slot and category; no flyout, no check", function()
    local c = bootState({ appearances = Fake.appearances(10, 0, CAT.Legs, 2000) })
    state().SelectSlot("legs")
    state().SetFilter("all")
    local tile = state().View().tiles[1]
    local sends = #c.ah.sends
    c.modifier = "DRESSUP"
    state().ClickTile(tile.appearance)
    equal(#c.dressUps, 1, "one preview")
    equal(c.dressUps[1].sourceID, TC.Appearances.DisplaySource(tile.appearance), "the tile's display source")
    equal(c.dressUps[1].location.made, true, "Blizzard's location")
    equal(c.dressUps[1].location.slotID, 7, "legs")
    equal(c.dressUps[1].categoryID, CAT.Legs, "the category")
    noOtherEffect(c, sends, "listed")
    noMisuse(c)
end)

test("dress-up: Ctrl on an unlisted tile previews the fallback source", function()
    local c = outsideState({ [WOOLLIES_ITEM] = 272 })
    c.appearanceOfSource[WOOLLIES_ITEM][1].sourcesNil = true
    sweep()
    c.advance(10)
    local tile = tileOf(WOOLLIES)
    local sends = #c.ah.sends
    c.modifier = "DRESSUP"
    state().ClickTile(tile.appearance)
    equal(#c.dressUps, 1, "one preview")
    equal(c.dressUps[1].sourceID, WOOLLIES_ITEM, "the source of GetAllAppearanceSources")
    equal(state().View().list, nil, "no flyout")
    equal(#c.ah.sends, sends, "nothing sent")
    noMisuse(c)
end)

test("dress-up: Ctrl on a weapon tile previews its source with the weapon's category", function()
    local c = slotState()
    state().SetFilter("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    state().SelectWeaponType(CAT.Dagger)
    local tile = state().View().tiles[1]
    c.modifier = "DRESSUP"
    state().ClickTile(tile.appearance)
    equal(#c.dressUps, 1, "one preview")
    equal(c.dressUps[1].sourceID, tile.appearance.id * 10 + 3, "the dagger's display source")
    equal(c.dressUps[1].location.slotID, 16, "main hand")
    equal(c.dressUps[1].categoryID, CAT.Dagger, "the weapon category, as Collections passes it")
    noMisuse(c)
end)

test("dress-up: a placeholder tile, a look with no source or a client without the function does nothing and raises nothing", function()
    local c, tabs = visitTwice({ appearances = Fake.appearances(10, 0, CAT.Legs, 2000) })
    tabs[1].scripts.OnClick(tabs[1])
    state().SelectSlot("legs")
    state().SetFilter("all")
    c.advance(1)
    local frames = tileFrames(c)
    c.modifier = "DRESSUP"
    frames[1].appearance = nil
    c.click(frames[1].button)
    equal(#c.dressUps, 0, "a placeholder previews nothing")
    c.click(frames[2].button)
    equal(#c.dressUps, 1, "a tile with a look does")
    state().ClickTile({ id = 1, slot = "nonsense" })
    state().ClickTile({ id = 1, slot = "legs", category = CAT.Legs, categories = {} })
    equal(#c.dressUps, 1, "an unknown slot and a look with no source preview nothing")
    local call = DressUpCollectionAppearance
    DressUpCollectionAppearance = nil
    state().ClickTile(state().View().tiles[1].appearance)
    DressUpCollectionAppearance = function() error("fake: dress-up failed") end
    state().ClickTile(state().View().tiles[1].appearance)
    DressUpCollectionAppearance = call
    equal(#c.dressUps, 1, "no call without the function or when it raises")
    equal(state().View().list, nil, "and no flyout")
end)

test("dress-up: without the modifier a click behaves as before and makes no preview", function()
    local c = bootState({ appearances = Fake.appearances(10, 0, CAT.Legs, 2000) })
    state().SelectSlot("legs")
    state().SetFilter("all")
    local tile = state().View().tiles[1]
    local sends = #c.ah.sends
    state().ClickTile(tile.appearance)
    c.advance(10)
    equal(#c.dressUps, 0, "no preview")
    check(#c.ah.sends > sends, "the check started")
    c.modifier = "CHATLINK"
    state().ClickTile(state().View().tiles[2].appearance)
    equal(#c.dressUps, 0, "a Shift-click makes no preview either")
    noMisuse(c)
end)
end)()

---------------------------------------------------------------- Jump to an item's look (State.ShowLook)

;(function()
-- The view's filters as one text: Show / For sale only / class / armor
-- type / weapon type / unticked Source entries / sort.
local function filters()
    local v = state().View()
    local show, sort, off = nil, nil, {}
    for _, e in ipairs(v.filters) do if e.selected then show = e.value end end
    for _, e in ipairs(v.sorts) do if e.selected then sort = e.value end end
    for _, e in ipairs(v.sources) do if not e.selected then off[#off + 1] = tostring(e.value) end end
    return table.concat({ tostring(show), tostring(v.forSaleOnly), v.classes.text,
        v.armorTypes and v.armorTypes.text or "-", v.weaponTypes and v.weaponTypes.text or "-",
        table.concat(off, ","), tostring(sort) }, " / ")
end
local function lit()
    local out = {}
    for _, tile in ipairs(state().View().tiles) do
        if tile.highlight then out[#out + 1] = tile.appearance.id end
    end
    return table.concat(out, ",")
end
-- The class fixture's head looks on the shown tab (Enter), Show All.
local function lookState(filler, opts)
    local c = classState(filler, opts)
    state().Enter()
    return c
end
local function link(itemID, name)
    return ("|cff1eff00|Hitem:%d::::::::60:::::|h[%s]|h|r"):format(itemID, name or "Item")
end
local function said(c, msg)
    local from = #c.printed
    SlashCmdList.TC(msg)
    local out = {}
    for i = from + 1, #c.printed do out[#out + 1] = plain(c.printed[i]) end
    return table.concat(out, "\n")
end

test("look: on page 3 under the current sort: slot selected, search cleared, page 3, tile highlighted; the other filters unchanged", function()
    local c = lookState(80)
    state().SelectSlot("feet")
    state().SetSearch("Cloth")
    local before = filters()
    -- the Warlock's looks: 101, 105, 106, then 2001 on; 2046 is the 49th
    equal(state().ShowLook(20461), true, "answers the tile")
    local v = state().View()
    equal(chosenSlot(v), "Head", "the look's slot")
    equal(v.search, "", "the search cleared")
    equal(v.page, 3, "the page holding it")
    equal(lit(), "2046", "that tile highlighted")
    equal(filters(), before, "no other filter changed")
    local changes = c.changes
    c.advance(3)
    equal(lit(), "", "the highlight ends after a few seconds")
    check(c.changes > changes, "and the panel is told")
    noErrors(c, "page 3")
end)

test("look: Show Not collected and the look collected: Show becomes All, saved; class, armor, Source and For sale only unchanged", function()
    local c = lookState()
    c.collectedSources[1011] = true
    state().Refresh()
    state().SelectClass(1)
    state().SelectArmorType("Cloth")
    state().SetFilter("notCollected")
    equal(shownIDs(), "", "Show and Cloth hide the collected cloth hood")
    state().ShowLook(1011)
    equal(filters(), "all / false / Warrior / Subclass 4.1 / - /  / default", "Show All, the rest as it was")
    equal(TransmogCheckerDB.browser.show, "all", "saved as a click saves it")
    equal(lit(), "101", "the tile")
    noErrors(c, "show")
end)

test("look: armor type Leather and a cloth look: All armor types, saved; Show unchanged. A class that cannot wear it: All classes", function()
    local c = lookState()
    state().SelectClass(1)
    state().SelectArmorType("Leather")
    state().SetFilter("notCollected")
    state().ShowLook(1011)
    equal(filters(), "notCollected / false / Warrior / All armor types / - /  / default", "armor type loosened only")
    equal(TransmogCheckerDB.browser.armorType, "all", "saved")
    equal(lit(), "101", "the cloth hood")
    -- the Warlock wears no plate: the class becomes All classes
    state().SelectClass(9)
    state().ShowLook(1041)
    equal(filters(), "notCollected / false / All classes / All armor types / - /  / default", "class loosened")
    equal(TransmogCheckerDB.browser.class, "all", "saved")
    equal(lit(), "104", "the plate helm")
    noErrors(c, "armor")
end)

test("look: For sale only on and the look not for sale: For sale only off, saved", function()
    local c = lookState()
    state().SetForSaleOnly(true)
    state().ShowLook(1011)
    equal(filters(), "all / false / Warlock / - / - /  / default", "For sale only off")
    equal(TransmogCheckerDB.browser.forSaleOnly, false, "saved")
    equal(lit(), "101", "the tile")
    noErrors(c, "for sale")
end)

test("look: the Source filter leaving out the look's only source type ticks that type again, the others stay unticked", function()
    local c = lookState()
    state().SetSource(4, false)
    state().SetSource(2, false)
    equal(shownIDs(), "", "World Drop unticked hides every look")
    state().ShowLook(1011)
    equal(filters(), "all / false / Warlock / - / - / 2 / default", "World Drop ticked, Quest still not")
    equal(lit(), "101", "the tile")
    noErrors(c, "source")
end)

test("look: weapon slot: a look of another weapon type selects its type; one the class has none of widens to All classes", function()
    local c = slotState({ appearances = everyWeapon() })
    state().Enter()
    state().SetFilter("all")
    state().SelectSlot("mainhand")
    c.advance(1)
    state().SelectClass("all")
    state().SelectWeaponType(CAT.Dagger)
    state().ShowLook(14011)
    equal(filters(), "all / false / All classes / - / One-Handed Swords /  / default", "One-Handed Swords chosen")
    equal(lit(), "1401", "the sword")
    -- the Warlock has no one-handed axes
    state().SelectClass(9)
    state().SelectWeaponType(nil)
    state().ShowLook(13011)
    equal(filters(), "all / false / All classes / - / All weapon types /  / default", "All classes")
    equal(lit(), "1301", "the axe")
    -- from another slot: the slot follows the look
    state().SelectSlot("head")
    state().ShowLook(14021)
    equal(chosenSlot(state().View()), "Main hand", "back on the main hand")
    equal(lit(), "1402", "the second sword")
    noErrors(c, "weapons")
end)

test("look: a weapon slot whose weapon types are not learnt yet: the jump ends once they are", function()
    local c = slotState({ appearances = everyWeapon() })
    state().Enter()
    state().SetFilter("all")
    equal(state().ShowLook(14011), true, "answers that it waits")
    equal(lit(), "", "no list yet")
    c.advance(1)
    equal(chosenSlot(state().View()), "Main hand", "main hand")
    equal(lit(), "1401", "the sword once the weapon types are learnt")
    noErrors(c, "waiting")
end)

test("look: a Shift-click on a row of the tab's own item list links the item and does not jump", function()
    local c, rows = modifiedClickFlyout()
    local getItemInfo = C_Item.GetItemInfo
    C_Item.GetItemInfo = function(item) return "Item", link(c.idOf(item)) end
    c.modifier = "CHATLINK"
    rows[1].scripts.OnMouseUp(rows[1], "LeftButton")
    C_Item.GetItemInfo = getItemInfo
    equal(#c.modifiedClicks, 1, "linked")
    check(state().View().list ~= nil, "the item list stays open")
    equal(lit(), "", "no jump")
    noErrors(c, "own row")
end)

-- Ten legs looks and Ancestral Woollies (64241, item 157220), which the
-- client's list leaves out (as measured in game on 2026-12-02).
local WOOLLIES, WOOLLIES_ITEM = 64241, 157220
local function woolliesState()
    local list = Fake.appearances(10, 0, CAT.Legs, 2000)
    list[#list + 1] = { id = WOOLLIES, uiOrder = 0, sources = { WOOLLIES_ITEM }, category = CAT.Legs,
        outsideList = true, classes = {} }
    list[#list + 1] = { id = 900, uiOrder = 0, sources = { 9001 }, category = CAT.Warglaives, classes = {} }
    local c = bootState({ appearances = list })
    state().Refresh()
    state().Enter()
    state().SetFilter("all")
    return c
end

test("look: a look the client's list leaves out and the slot's scan found gets its tile", function()
    local c = woolliesState()
    state().SelectSlot("legs")
    c.ah.listings = { listing("Item " .. WOOLLIES_ITEM, WOOLLIES_ITEM, 272) }
    state().ScanAgain()
    c.advance(10)
    state().SelectSlot("head")
    state().SetSearch("nothing")
    equal(state().ShowLook(link(WOOLLIES_ITEM, "Ancestral Woollies")), true, "answers the tile")
    equal(chosenSlot(state().View()), "Legs", "legs")
    equal(state().View().search, "", "search cleared")
    equal(lit(), tostring(WOOLLIES), "its tile")
    noErrors(c, "unlisted")
end)

test("look: no appearance, no slot, or left out and not scanned: filters, search and page stay; the tab says why", function()
    local c = woolliesState()
    state().SelectSlot("legs")
    state().SetSearch("Item")
    local before, page = filters(), state().View().page
    local function unchanged(what)
        local v = state().View()
        equal(filters(), before, what .. ": filters")
        equal(v.search .. " " .. v.page .. " " .. chosenSlot(v), "Item " .. page .. " Legs", what .. ": search, page, slot")
        equal(lit(), "", what .. ": no highlight")
    end
    equal(state().ShowLook(777777), false, "no appearance")
    equal(state().View().status, "This item has no appearance.", "the line")
    unchanged("no appearance")
    equal(state().ShowLook(9001), false, "a category no slot lists")
    equal(state().View().status, "No slot of this tab lists this item's look.", "the line")
    unchanged("no slot")
    equal(state().ShowLook(WOOLLIES_ITEM), false, "left out, not scanned")
    equal(state().View().status, "This look is not in the Legs list. A scan of the slot finds it if it is for sale.",
        "the line")
    unchanged("not scanned")
    c.advance(8)
    equal(state().View().status, "Not scanned yet", "the line ends after a few seconds")
    -- a scan that does not find it
    state().ScanAgain()
    c.advance(10)
    state().ShowLook(WOOLLIES_ITEM)
    equal(state().View().status, "This look is not in the Legs list, and the slot's last scan did not find it for sale.",
        "after a scan")
    unchanged("scanned")
    -- a raise is no error
    local getItemInfo = C_TransmogCollection.GetItemInfo
    C_TransmogCollection.GetItemInfo = function() error("fake: GetItemInfo failed") end
    local ok, answer = pcall(state().ShowLook, 20011)
    C_TransmogCollection.GetItemInfo = getItemInfo
    check(ok and answer == false, "a raise answers false, raises nothing")
    check(tostring(state().lastError):find("GetItemInfo failed", 1, true), "kept in lastError")
    unchanged("raise")
    noErrors(c, "no tile")
end)

-- The whole addon, the tab shown on head, a search that hides the cloth hood.
local function shownTab()
    local c, tabs = visitTwice(classFixture(30))
    tabs[1].scripts.OnClick(tabs[1])
    state().SetSearch("Leather")
    return c, tabs
end
local function litFrame(c, id)
    for _, frame in ipairs(tileFrames(c)) do
        if frame.appearance and frame.appearance.id == id and visible(frame) then return frame.highlight == true end
    end
    return false
end

test("look: a Shift-click on an item link while the tab is shown jumps; not with a chat box open, another modifier or the tab not shown", function()
    local c = shownTab()
    c.modifier = "CHATLINK"
    c.activeChat = {}
    HandleModifiedItemClick(link(1011, "Cloth Hood"))
    equal(state().View().search, "Leather", "an open chat box takes the link: no jump")
    c.activeChat = nil
    c.modifier = "DRESSUP"
    HandleModifiedItemClick(link(1011, "Cloth Hood"))
    equal(state().View().search, "Leather", "Ctrl: no jump")
    c.modifier = "CHATLINK"
    HandleModifiedItemClick(link(1011, "Cloth Hood"))
    equal(state().View().search, "", "jumped: search cleared")
    equal(lit(), "101", "the tile highlighted")
    check(litFrame(c, 101), "its frame drawn highlighted")
    equal(c.modifiedClicks[#c.modifiedClicks], link(1011, "Cloth Hood"), "Blizzard's handler still ran")
    -- the tab not shown
    state().SetSearch("Leather")
    selectBuy()
    HandleModifiedItemClick(link(1011, "Cloth Hood"))
    equal(state().View().search, "Leather", "Buy tab shown: no jump")
    equal(AuctionHouseFrame.displayMode[1], "BuyTab", "the window stays on Buy")
    noErrors(c, "shift-click")
end)

test("look: /tc look with the auction house closed says it must be open; open, it shows the tab and jumps", function()
    local c = login(classFixture(30))
    equal(said(c, "look 1011"), "TC: Open the auction house to show an item's look.", "never opened")
    c.openAuction()
    local tab = tabsOf(c)[1]
    equal(tab.selected, false, "the window opens on Buy")
    equal(said(c, "look " .. link(1011, "Cloth Hood")), "", "prints nothing")
    equal(tab.selected, true, "our tab selected")
    equal(lit(), "101", "the tile highlighted")
    c.closeAuction()
    equal(said(c, "look 1011"), "TC: Open the auction house to show an item's look.", "closed again")
    local usage = "TC: /tc look <item link or id> shows the item's look on the Appearances tab of the open auction house."
    equal(said(c, "look"), usage, "no item: the help line")
    equal(said(c, "look hood"), usage, "not a link or an id: the help line")
    noErrors(c, "slash look")
end)

-- QA's findings on jump-to-look (fix spec 1-7).
test("look: a search the player types while a jump waits drops the jump (QA1)", function()
    local c = slotState({ appearances = everyWeapon() })
    state().Enter()
    state().SetFilter("all")
    equal(state().ShowLook(14011), true, "waits for the weapon types")
    state().SetSearch("Item 1302")
    c.advance(1)
    equal(state().View().search, "Item 1302", "the search typed after the jump started")
    equal(lit(), "", "no tile lit")
    noErrors(c, "qa1")
end)

test("look: a Show or sort change while a jump waits drops it; the jump's own changes do not", function()
    local function waiting()
        local c = slotState({ appearances = everyWeapon() })
        state().Enter()
        state().SetFilter("all")
        state().SelectClass("all")
        equal(state().ShowLook(14011), true, "waits for the weapon types")
        return c
    end
    local c = waiting()
    state().SetFilter("notCollected")
    c.advance(1)
    equal(filters():match("^%S+"), "notCollected", "Show as the player chose")
    equal(lit(), "", "filter: no tile lit")
    c = waiting()
    state().SetSort("priceHigh")
    c.advance(1)
    equal(lit(), "", "sort: no tile lit")
    c = waiting()
    c.advance(1)
    equal(lit(), "1401", "untouched: the jump lands")
    noErrors(c, "dropped")
end)

test("look: a waiting jump, then a newer jump with no appearance: the older does not land (QA7c)", function()
    local c = slotState({ appearances = everyWeapon() })
    state().Enter()
    state().SetFilter("all")
    equal(state().ShowLook(14011), true, "the first waits")
    equal(state().ShowLook(777777), false, "the second has no appearance")
    c.advance(1)
    equal(lit(), "", "the older jump does not land after a newer one failed")
    equal(state().View().status, "This item has no appearance.", "the newer one's line stays")
    noErrors(c, "qa7c")
end)

test("look: a jump as the scan starts, Price low to high: the tile stays on the page shown as prices arrive (QA6b)", function()
    local prices = {}
    for id = 1001, 1360 do prices[id] = 100000 - id end
    local c = scanState(prices, { saved = { scanWhenShown = false, show = "all", sort = "priceLow" } })
    state().Enter()
    state().ScanAgain()
    local look = 1300
    equal(state().ShowLook(look * 10 + 1), true, "the tile")
    local function onPage()
        for _, t in ipairs(state().View().tiles) do
            if t.appearance and t.appearance.id == look then return true end
        end
        return false
    end
    for _, dt in ipairs({ 0, 0.3, 0.6, 1, 2, 30 }) do
        c.advance(dt)
        check(onPage(), ("+%.1f s: the jumped-to look on the page shown, page %d"):format(dt, state().View().page))
    end
    equal(lit(), "", "the highlight lasted its 3 s only")
    -- the player's own page turn ends it
    local page = state().View().page
    state().PreviousPage()
    state().ScanAgain()
    c.advance(30)
    equal(state().View().page, page - 1, "a new scan leaves the page the player turned to")
    noErrors(c, "qa6b")
end)

test("look: /tc look from the Buy tab with Scan when shown on browses only the look's slot (QA3b)", function()
    local c = login({ appearances = manySlots(), saved = { scanWhenShown = true, show = "all", sort = "priceLow", slot = "head" } })
    c.openAuction()
    local before = #c.ah.sends
    equal(said(c, "look 20011"), "", "prints nothing")
    c.advance(30)
    check(#c.ah.sends > before, "a scan went out")
    for i = before + 1, #c.ah.sends do
        local first = (c.ah.sends[i].query.itemClassFilters or {})[1]
        equal(first and first.inventoryType, Enum.InventoryType.IndexLegsType, "send " .. (i - before) .. " is the legs scan's")
    end
    equal(chosenSlot(state().View()), "Legs", "legs")
    noErrors(c, "qa3b")
end)

test("look: the line saying why a look has no tile ends when the player picks another slot (QA2)", function()
    local c = woolliesState()
    state().SelectSlot("legs")
    equal(state().ShowLook(WOOLLIES_ITEM), false, "no tile")
    state().SelectSlot("head")
    equal(state().View().status, "Not scanned yet", "Head's own line")
    noErrors(c, "qa2")
end)

test("look: a Shift-click on an item with no look is silent; /tc look still says why (QA5)", function()
    local c = shownTab()
    c.modifier = "CHATLINK"
    local status = state().View().status
    HandleModifiedItemClick(link(777777, "Healing Potion"))
    equal(state().View().status, status, "no line for a stack split")
    equal(state().View().search, "Leather", "nothing changed")
    equal(said(c, "look 777777"), "", "/tc look prints nothing")
    equal(state().View().status, "This item has no appearance.", "the tab says why")
    noErrors(c, "qa5")
end)

test("look: a list not final while Collections is shown is no answer: the jump waits for the whole list", function()
    local c = narrowedState()
    local S = TC.BrowserState
    S.Enter()
    CollectionsJournal = { IsShown = function() return true end }
    local ok, err = pcall(function()
        S.Refresh()
        equal(S.View().count, "4 appearances", "the narrowed list shown")
        equal(S.ShowLook(10201), true, "waits")
        equal(lit(), "", "no tile yet")
    end)
    CollectionsJournal = nil
    check(ok, tostring(err))
    S.Refresh()
    c.advance(1)
    equal(lit(), "1020", "the tile once the list is whole")
end)

test("look: a slot whose last read found nothing and whose new read waits: the jump waits for that read", function()
    local c = narrowedState({ filterLag = "frame" })
    local S = TC.BrowserState
    S.Enter()
    local list = C_TransmogCollection.GetCategoryAppearances
    C_TransmogCollection.GetCategoryAppearances = function() error("fake: list read failed") end
    S.Refresh()
    C_TransmogCollection.GetCategoryAppearances = list
    S.SelectSlot("feet")
    equal(S.ShowLook(10201), true, "waits for the new read")
    c.frame()
    equal(chosenSlot(S.View()), "Head", "head")
    equal(lit(), "1020", "the tile once the read answered")
end)

test("look: /tc look with the auction house open and the tab opener raising prints nothing; the raise is kept", function()
    local c = login(classFixture(30))
    c.openAuction()
    local isShown = rawget(AuctionHouseFrame, "IsShown")
    AuctionHouseFrame.IsShown = function() error("fake: IsShown failed") end
    local out = said(c, "look 1011")
    AuctionHouseFrame.IsShown = isShown
    equal(out, "", "no line saying the auction house must be open")
    check(tostring(state().lastError):find("IsShown failed", 1, true), "kept in lastError")
end)
end)()

test("TC-15 no forbidden collection call was made in the whole run", function()
    equal(Fake.forbiddenTotal or 0, 0, "forbidden calls across every test")
end)

---------------------------------------------------------------- run

-- TC_ONLY=<text>: only the tests whose name holds the text (a developer's shortcut)
local only = os.getenv("TC_ONLY")
if only then
    local kept = {}
    for _, t in ipairs(tests) do if t.name:find(only, 1, true) then kept[#kept + 1] = t end end
    tests = kept
end
for _, t in ipairs(tests) do
    local ok, err = pcall(t.fn)
    print = realPrint
    if ok then
        realPrint("  ok    " .. t.name)
    else
        failures = failures + 1
        realPrint("  FAIL  " .. t.name .. "\n        " .. tostring(err))
    end
end
realPrint(("%d tests, %d failed"):format(#tests, failures))
os.exit(failures == 0 and 0 or 1)
