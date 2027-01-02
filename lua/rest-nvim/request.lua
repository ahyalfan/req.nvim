---@mod rest-nvim.request rest.nvim request APIs

local M = {}

local parser = require("rest-nvim.parser")
local utils = require("rest-nvim.utils")
local logger = require("rest-nvim.logger")
local config = require("rest-nvim.config")
local ui = require("rest-nvim.ui.result")
local nio = require("nio")
local jar = require("rest-nvim.cookie_jar")
local clients = require("rest-nvim.client")
local Context = require("rest-nvim.context").Context

---@class rest.Request.Body
---@field __TYPE "json"|"xml"|"raw"|"graphql"|"multipart_form_data"|"external"
---@field data any

---A part of `multipart/form-data` body. Either `value` or `path` is set.
---@class rest.Request.Body.MultipartPart
---@field name string Form field name (`name` of `Content-Disposition`)
---@field filename? string File name to send (`filename` of `Content-Disposition`)
---@field content_type? string `Content-Type` of the part
---@field headers string[] Other headers of the part, formatted as `Name: value`
---@field value? string Inline content of the part
---@field path? string Path of the file to upload as the part content

---@class rest.Request
---The request identifier (`nil` on anonymous requests. e.g. parsed from raw string)
---@field name? string
---@field method string The request method
---@field url string The request URL
---@field http_version? string The request HTTP protocol
---@field headers table<string,string[]>
---@field cookies rest.Cookie[]
---@field body? rest.Request.Body
---@field handlers fun()[]

---@class rest.Response
---@field status rest.Response.status Status information from response
---@field body string? Raw response body
---@field headers table<string,string[]> Response headers
---@field statistics table<string,string> Response statistics

---@class rest.Response.status
---@field code number
---@field version string
---@field text string

---@type rest.Request|nil
local rest_nvim_last_request = nil

---@class rest.RunRequestOpts
---@field update_ui? boolean Whether to update response UI
---@field update_request? boolean Whether to update request UI

---@param req rest.Request
---@param opts? rest.RunRequestOpts
local function run_request(req, opts)
    opts = opts or {}

    logger.debug("running request:" .. req.name)
    local client = clients.get_available_clients(req)[1]
    if not client then
        logger.error("can't find registered client available for request:\n" .. vim.inspect(req))
        vim.notify("Can't find registered client available for request", vim.log.levels.ERROR, { title = "rest.nvim" })
        return
    end
    rest_nvim_last_request = req

    _G.rest_request = req
    vim.api.nvim_exec_autocmds("User", {
        pattern = { "RestRequest", "RestRequestPre" },
    })
    _G.rest_request = nil

    -- NOTE: wrap with schedule to do vim stuffs outside of lua callback loop (`on_exit`
    -- callback from `vim.system()` call)
    ui.update({ request = req })
    local ok, res = pcall(client.request(req).wait)
    if not ok then
        logger.error("request failed: " .. tostring(res))
        vim.notify("request failed. See `:Rest logs` for more info", vim.log.levels.ERROR, { title = "rest.nvim" })
        return
    end
    ---@cast res rest.Response
    logger.info("request success")

    -- run request handler scripts
    logger.debug(("run %d handers"):format(#req.handlers))
    vim.iter(req.handlers):each(function(f)
        f(res)
    end)
    logger.info("handler done")

    _G.rest_request = req
    _G.rest_response = res
    vim.api.nvim_exec_autocmds("User", {
        pattern = { "RestResponse", "RestResponsePre" },
    })
    _G.rest_request = nil
    _G.rest_response = nil

    -- update cookie jar
    jar.update_jar(req.url, res)

    -- update result UI
    if opts.update_ui ~= false then
        ui.update({ response = res })
    end
    return res
    -- FIXME(boltless): return future to pass the command state
end

---Run request in current file.
---When `name` is not provided, run request on cursor position
---@param name string|nil name of the request
---@return nio.tasks.Task|nil task Task running the requests, `nil` if there is no request to run
function M.run(name)
    local req_node = parser.get_request_node(name)
    if not req_node then
        return
    end
    local ctx = Context:new()
    if config.env.enable and vim.b._rest_nvim_env_file then
        ctx:load_file(vim.b._rest_nvim_env_file)
    end
    local bufnr = vim.api.nvim_get_current_buf()
    return nio.run(function()
        local req = parser.parse(req_node, bufnr, ctx)
        if not req then
            logger.error("failed to parse request")
            vim.notify("failed to parse request", vim.log.levels.ERROR, { title = "rest.nvim" })
            return
        end
        local highlight = config.highlight
        if highlight.enable then
            utils.ts_highlight_node(0, req_node, require("rest-nvim.api").namespace, highlight.timeout)
        end
        run_request(req)
    end)
end

---run last request
---@return nio.tasks.Task|nil task Task running the requests, `nil` if there is no request to run
function M.run_last()
    local req = rest_nvim_last_request
    if not req then
        vim.notify("No last request found", vim.log.levels.WARN, { title = "rest.nvim" })
        return nil
    end
    -- run_request(req)
    return nio.run(function()
        run_request(req)
    end)
end

function M.last_request()
    return rest_nvim_last_request
end

---Run all requests in current file, one at a time from top to bottom.
---Stops at the first request that fails to parse or to send. The response of the
---last request is shown in the result pane.
---
---All requests share one context. Request-local variables (`request.variables.set()`
---in scripts) carry over to the following requests, take precedence over `@var`
---declared later in the file, and are discarded when the run ends, even if it fails.
---`client.global.set()` sets `vim.env` instead, which lasts for the whole Vim session.
---@return nio.tasks.Task|nil task Task running the requests, `nil` if there is no request to run
function M.run_all()
    local bufnr = vim.api.nvim_get_current_buf()
    local req_nodes = parser.get_all_request_nodes(bufnr) --use buffer active
    if not req_nodes or #req_nodes == 0 then -- check req_nodes not nill or zero array
        return
    end
    local ctx = Context:new()
    if config.env.enable and vim.b._rest_nvim_env_file then
        ctx:load_file(vim.b._rest_nvim_env_file)
    end

    logger.debug(string.format("[run_all] created context=%s", tostring(ctx)))

    return nio.run(function()
        local last_response
        for i, req_node in ipairs(req_nodes) do
            logger.debug(string.format("[run_all] parsing request #%d context=%s", i, tostring(ctx)))

            local req = parser.parse(req_node, bufnr, ctx, { preserve_local = true })

            if not req then
                logger.error("failed to parse request")
                vim.notify("failed to parse request", vim.log.levels.ERROR, { title = "rest.nvim" })
                return
            end
            local highlight = config.highlight
            if highlight.enable then
                utils.ts_highlight_node(0, req_node, require("rest-nvim.api").namespace, highlight.timeout)
            end
            last_response = run_request(req, {
                update_ui = false,
            })

            logger.debug(string.format("[run_all] after request #%d postId=%s", i, tostring(ctx:resolve("postId"))))

            if not last_response then
                return
            end
        end
        ui.update({ response = last_response })
    end)
end

return M
