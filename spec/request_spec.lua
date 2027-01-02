---@module 'luassert'

require("spec.minimal_init")

local nio = require("nio")
local clients = require("rest-nvim.client")
local request = require("rest-nvim.request")
local ui = require("rest-nvim.ui.result")

---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function() end

---Client that records requests instead of sending them
---@param fail_path? string requests to URLs containing this path fail
local function fake_client(fail_path)
    local client = { name = "fake", sent = {}, responses = {} }
    function client.available()
        return true
    end
    function client.request(req)
        table.insert(client.sent, req.url)
        local future = nio.control.future()
        if fail_path and req.url:find(fail_path, 1, true) then
            future.set_error("connection refused")
        else
            ---@type rest.Response
            local res = {
                status = { code = 200, version = "HTTP/1.1", text = "OK" },
                headers = {},
                body = vim.json.encode({ token = "abc123" }),
                statistics = {},
            }
            table.insert(client.responses, res)
            future.set(res)
        end
        return future
    end
    return client
end

---@param predicate fun():boolean
local function wait_until(predicate)
    for _ = 1, 100 do
        if predicate() then
            return
        end
        nio.sleep(10)
    end
    error("timed out")
end

describe("run_all", function()
    local original_clients, original_update
    local ui_updates
    before_each(function()
        original_clients = clients.clients
        original_update = ui.update
        ui_updates = {}
        -- record UI updates without rendering: result pane buffers from other spec files
        -- still exist while this file gets a fresh `rest-nvim.ui.result` module
        ---@diagnostic disable-next-line: duplicate-set-field
        ui.update = function(data)
            table.insert(ui_updates, data)
        end
        vim.cmd.edit("spec/examples/run_all.http")
    end)
    after_each(function()
        clients.clients = original_clients
        ui.update = original_update
    end)

    nio.tests.it("carries request-local variables over to the following requests", function()
        local client = fake_client()
        clients.clients = { client }
        assert(request.run_all()).wait()
        assert.same({
            "https://example.com/login",
            "https://example.com/profile?token=abc123",
            -- request-local variable takes precedence over `@token = from-file`
            "https://example.com/override?token=abc123",
        }, client.sent)
        -- response of the last request is shown
        assert.equal(client.responses[3], ui_updates[#ui_updates].response)
    end)

    nio.tests.it("leaves no request-local variables after a successful run", function()
        local client = fake_client()
        clients.clients = { client }
        assert(request.run_all()).wait()
        assert.is_nil(vim.env.token)
        client.sent = {}
        request.run("profile")
        wait_until(function()
            return #client.sent == 1
        end)
        assert.same({ "https://example.com/profile?token=" }, client.sent)
    end)

    nio.tests.it("stops at a failed request and leaves no request-local variables", function()
        local client = fake_client("/profile")
        clients.clients = { client }
        assert(request.run_all()).wait()
        assert.same({
            "https://example.com/login",
            "https://example.com/profile?token=abc123",
        }, client.sent)
        for _, data in ipairs(ui_updates) do
            assert.is_nil(data.response)
        end
        assert.is_nil(vim.env.token)
        client.sent = {}
        request.run("override")
        wait_until(function()
            return #client.sent == 1
        end)
        assert.same({ "https://example.com/override?token=from-file" }, client.sent)
    end)
end)
