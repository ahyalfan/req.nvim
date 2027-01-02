---@mod rest-nvim.parser rest.nvim http syntax parsing module
---
---@brief [[
---
--- rest.nvim `.http` syntax parsing module.
--- rest.nvim uses `tree-sitter-http` as a core parser for `.http` syntax
---
---@brief ]]

local parser = {}

local Context = require("rest-nvim.context").Context
local utils = require("rest-nvim.utils")
local logger = require("rest-nvim.logger")
local jar = require("rest-nvim.cookie_jar")
local nio = require("nio")

---@alias Source integer|string Buffer or string which the `node` is extracted

local NAMED_REQUEST_QUERY = vim.treesitter.query.parse(
    "http",
    [[
(section
  (request_separator
    value: (_) @name)
  request: (_)) @request
(section
  (comment
    name: (_) @_keyword
    value: (_) @name
    (#eq? @_keyword "name"))
  request: (_)) @request
]]
)

---@param node TSNode
---@param field string
---@param source Source
---@return string|nil
local function get_node_field_text(node, field, source)
    local n = node:field(field)[1]
    return n and vim.treesitter.get_node_text(n, source) or nil
end

---@param src string
---@param context rest.Context
---@return string
---@return integer
local function expand_variables(src, context)
    -- remove $dotenv tags, which are used by the vscode rest client for cross compatibility
    src = src:gsub("%$dotenv ", ""):gsub("%$DOTENV ", "")
    return src:gsub("{{(.-)}}", function(name)
        name = vim.trim(name)
        local res = context:resolve(name)
        return res
    end)
end

---@param req_node TSNode Tree-sitter request node
---@param source Source
---@param context rest.Context
---@return table<string,string[]> headers
local function parse_headers(req_node, source, context)
    local headers = vim.defaulttable(function()
        return {}
    end)
    local header_nodes = req_node:field("header")
    for _, node in ipairs(header_nodes) do
        local key = assert(get_node_field_text(node, "name", source))
        local value = get_node_field_text(node, "value", source)
        key = expand_variables(key, context):lower()
        if value then
            value = expand_variables(value, context)
            table.insert(headers[key], value)
        else
            headers[key] = {}
        end
    end
    return setmetatable(headers, nil)
end

---@param str string
---@return boolean
local function validate_json(str)
    local ok, _ = pcall(vim.json.decode, str)
    return ok
end

---@param str string
---@return boolean
local function validate_xml(str)
    local xml2lua = require("xml2lua")
    local handler = require("xmlhandler.tree"):new()
    local xml_parser = xml2lua.parser(handler)
    local ok = pcall(function(t)
        return xml_parser:parse(t)
    end, str)
    return ok
end

---@param str string
---@return string?
local function parse_urlencoded_form(str)
    local query_pairs = vim.split(str, "&")
    return vim.iter(query_pairs)
        :map(function(query)
            local key, value = query:match("([^=]+)=?(.*)")
            if not key then
                logger.error(("Error while parsing query '%s' from urlencoded form '%s'"):format(query_pairs, str))
                return nil
            end
            return vim.trim(key) .. "=" .. vim.trim(value)
        end)
        :join("&")
end

---Parse the `; key=value` parameters that follow the first token of a header value,
---e.g. `; name="field"; filename="a.txt"` of a `Content-Disposition` header.
---Values can be quoted strings, in which `\` escapes the next character.
---@param str string
---@return table<string,string> params parameter names are lower-cased
local function parse_header_params(str)
    local params = {}
    local pos = 1
    while true do
        local _, key_end, key = str:find("^%s*;%s*([^%s=;]+)%s*=%s*", pos)
        if not key_end then
            break
        end
        pos = key_end + 1
        local value = {}
        if str:sub(pos, pos) == '"' then
            pos = pos + 1
            while pos <= #str and str:sub(pos, pos) ~= '"' do
                if str:sub(pos, pos) == "\\" then
                    pos = pos + 1
                end
                table.insert(value, str:sub(pos, pos))
                pos = pos + 1
            end
            -- skip the closing quote
            pos = pos + 1
        else
            local token = str:match("^[^;]*", pos)
            table.insert(value, vim.trim(token))
            pos = pos + #token
        end
        params[key:lower()] = table.concat(value)
    end
    return params
end

---Resolve a file path written in a `.http` file.
---Relative paths are resolved from the directory of the `.http` file.
---@param path string
---@param source integer buffer of the `.http` file
---@return string
local function resolve_file_path(path, source)
    path = vim.fs.normalize(path)
    if path:match("^/") or path:match("^%a:/") then
        return path
    end
    local basepath = vim.fs.dirname(vim.api.nvim_buf_get_name(source))
    ---@diagnostic disable-next-line: undefined-field
    basepath = basepath:gsub("^" .. vim.pesc(vim.uv.cwd() .. "/"), "")
    return vim.fs.normalize(vim.fs.joinpath(basepath, path))
end

---@class rest.parser.RawMultipartPart
---@field headers string[] header lines
---@field body string[] content lines
---@field in_body boolean

---Split a multipart body into its parts (RFC 2046 section 5.1.1).
---The boundary is taken from the first line of the body (`--boundary`).
---@param text string
---@return rest.parser.RawMultipartPart[]|nil parts
---@return string? err
local function split_multipart(text)
    local normalized = text:gsub("\r\n", "\n")
    local lines = vim.split(normalized, "\n", { plain = true })
    local boundary = lines[1]:match("^%-%-(.-)%s*$")
    if not boundary or boundary == "" then
        return nil, "multipart body must start with a boundary delimiter line (`--boundary`)"
    end
    local delimiter = "--" .. boundary
    local close_delimiter = delimiter .. "--"
    local parts = {}
    for _, line in ipairs(lines) do
        -- delimiter lines may be followed by whitespace (transport padding)
        local trimmed = line:match("^(.-)%s*$")
        if trimmed == close_delimiter then
            return parts
        elseif trimmed == delimiter then
            table.insert(parts, { headers = {}, body = {}, in_body = false })
        else
            local part = parts[#parts]
            if part.in_body then
                table.insert(part.body, line)
            elseif trimmed == "" then
                part.in_body = true
            else
                table.insert(part.headers, line)
            end
        end
    end
    return nil, ("multipart body is missing the closing delimiter `%s`"):format(close_delimiter)
end

---@param raw rest.parser.RawMultipartPart
---@param source Source
---@param context rest.Context
---@return rest.Request.Body.MultipartPart|nil part
---@return string? err
local function parse_multipart_part(raw, source, context)
    ---@type rest.Request.Body.MultipartPart
    local part = { name = "", headers = {} }
    local disposition
    for _, line in ipairs(raw.headers) do
        local key, value = line:match("^%s*([^:]-)%s*:%s*(.-)%s*$")
        if not key or key == "" then
            return nil, ("invalid header in multipart body: '%s'"):format(line)
        end
        value = expand_variables(value, context)
        local lower_key = key:lower()
        if lower_key == "content-disposition" then
            disposition = value
        elseif lower_key == "content-type" then
            part.content_type = value
        else
            table.insert(part.headers, key .. ": " .. value)
        end
    end
    local disposition_type, params_str = (disposition or ""):match("^%s*([^;%s]+)(.*)$")
    if not disposition_type or disposition_type:lower() ~= "form-data" then
        return nil, 'every part of multipart body needs a `Content-Disposition: form-data; name="..."` header'
    end
    local params = parse_header_params(params_str)
    if not params.name or params.name == "" then
        return nil, ("missing `name` in multipart body header 'Content-Disposition: %s'"):format(disposition)
    end
    part.name = params.name
    part.filename = params.filename

    local content = table.concat(raw.body, "\n")
    -- `< path` and `<@ path` both upload the file as-is: curl reads it from disk,
    -- which is safe for binary and large files
    local file_path = not content:find("\n", 1, true) and content:match("^<@?%s+(%S.-)%s*$")
    if file_path then
        if type(source) ~= "number" then
            return nil, "can't upload file from multipart body on non-existing http file"
        end
        ---@cast source integer
        part.path = resolve_file_path(expand_variables(file_path, context), source)
        ---@diagnostic disable-next-line: undefined-field
        if not vim.uv.fs_stat(part.path) then
            return nil, ("file to upload not found: '%s'"):format(part.path)
        end
    else
        part.value = expand_variables(content, context)
    end
    return part
end

---Parse `multipart/form-data` body (RFC 7578).
---tree-sitter-http doesn't split the parts, so they are parsed from the body text.
---@param text string
---@param source Source
---@param context rest.Context
---@return rest.Request.Body.MultipartPart[]|nil parts
---@return string? err
local function parse_multipart_form_data(text, source, context)
    local raw_parts, err = split_multipart(text)
    if not raw_parts then
        return nil, err
    end
    if #raw_parts == 0 then
        return nil, "multipart body has no parts"
    end
    local parts = {}
    for _, raw in ipairs(raw_parts) do
        local part, part_err = parse_multipart_part(raw, source, context)
        if not part then
            return nil, part_err
        end
        table.insert(parts, part)
    end
    return parts
end

---@param content_type string?
---@param body_node TSNode
---@param source Source
---@param context rest.Context
---@return rest.Request.Body|nil
function parser.parse_body(content_type, body_node, source, context)
    local body = {}
    local node_type = body_node:type()
    ---@cast body rest.Request.Body
    if node_type == "external_body" then
        body.__TYPE = "external"
        local path = assert(get_node_field_text(body_node, "path", source))
        if type(source) ~= "number" then
            logger.error("can't parse external body on non-existing http file")
            return
        end
        ---@cast source integer
        local basepath = vim.fs.dirname(vim.api.nvim_buf_get_name(source))
        ---@diagnostic disable-next-line: undefined-field
        basepath = basepath:gsub("^" .. vim.pesc(vim.uv.cwd() .. "/"), "")
        path = vim.fs.normalize(vim.fs.joinpath(basepath, path))
        body.data = {
            name = get_node_field_text(body_node, "name", source),
            path = path,
        }
        local body_text = vim.treesitter.get_node_text(body_node, source)
        if vim.startswith(body_text, "<@") then
            logger.debug("external body with '<@' prefix")
            return body
        end
        local file_content = utils.read_file(path)
        file_content = expand_variables(file_content, context)
        body.data.content = file_content
    elseif node_type == "graphql_body" then
        body.__TYPE = "graphql"
        local query_text = vim.treesitter.get_node_text(assert(body_node:named_child(0)), source)
        query_text = expand_variables(query_text, context)
        local variables_text
        local variables_node = body_node:named_child(1)
        if variables_node then
            variables_text = vim.treesitter.get_node_text(variables_node, source)
            variables_text = expand_variables(variables_text, context)
        end
        body.data = vim.json.encode({
            query = query_text,
            variables = variables_text and vim.json.decode(variables_text),
        })
        logger.debug(body.data)
    elseif node_type == "json_body" or content_type == "application/json" then
        body.__TYPE = "json"
        body.data = vim.trim(vim.treesitter.get_node_text(body_node, source))
        body.data = expand_variables(body.data, context)
        local ok = validate_json(body.data)
        if not ok then
            logger.warn("invalid json: '" .. body.data .. "'")
            return nil
        end
    elseif node_type == "xml_body" or content_type == "application/xml" then
        body.__TYPE = "xml"
        body.data = vim.trim(vim.treesitter.get_node_text(body_node, source))
        body.data = expand_variables(body.data, context)
        local ok = validate_xml(body.data)
        if not ok then
            logger.warn("invalid xml: '" .. body.data .. "'")
            return nil
        end
    elseif node_type == "raw_body" then
        local text = vim.treesitter.get_node_text(body_node, source)
        if content_type and vim.startswith(content_type, "application/x-www-form-urlencoded") then
            body.__TYPE = "raw"
            body.data = parse_urlencoded_form(text)
            body.data = expand_variables(body.data, context)
            if not body.data then
                logger.error("Error while parsing urlencoded form")
                return nil
            end
        else
            body.__TYPE = "raw"
            body.data = text
        end
    elseif node_type == "multipart_form_data" then
        body.__TYPE = "multipart_form_data"
        local text = vim.treesitter.get_node_text(body_node, source)
        local parts, err = parse_multipart_form_data(text, source, context)
        if not parts then
            logger.error(err)
            return nil
        end
        body.data = parts
    end
    return body
end

---In-place variables can be evaluated in loaded buffers due to treesitter limitations
---@param source integer
---@param ctx rest.Context
---@param endline number zero-based line number
function parser.eval_context(source, ctx, endline)
    vim.validate({ source = { source, "number" } })
    local startline = ctx.linenr
    for ln = startline, endline do
        local start_node = vim.treesitter.get_node({ pos = { ln, 0 } })
        if start_node then
            local node = utils.ts_find(start_node, "variable_declaration", true)
            if node then
                parser.parse_variable_declaration(node, source, ctx)
            end
        end
    end
end

---@return TSNode? node TSNode with type `section`
function parser.get_request_node_by_cursor()
    local node = vim.treesitter.get_node()
    if node then
        node = utils.ts_find(node, "section")
        if not node then
            logger.error("can't find request section node")
            return
        elseif node:has_error() then
            logger.error(utils.ts_node_error_log(node))
            return
        elseif #node:field("request") < 1 then
            logger.error("request section doesn't have request node")
            return
        end
    end
    return node
end

---@param source Source
---@return TSNode[]
function parser.get_all_request_nodes(source)
    local _, tree = utils.ts_parse_source(source)
    local result = {}
    for node, _ in tree:root():iter_children() do
        if node:type() == "section" and #node:field("request") > 0 then
            table.insert(result, node)
        end
    end
    return result
end

---@return TSNode?
function parser.get_request_node_by_name(name)
    local source = 0
    local _, tree = utils.ts_parse_source(source)
    local query = NAMED_REQUEST_QUERY
    for id, node, _metadata, _match in query:iter_captures(tree:root(), source) do
        local capture_name = query.captures[id]
        if capture_name == "name" and vim.treesitter.get_node_text(node, source) == name then
            local find = utils.ts_find(node, "section")
            if find then
                return find
            end
        end
    end
end

---@param vd_node TSNode
---@param source Source
---@param ctx rest.Context
function parser.parse_variable_declaration(vd_node, source, ctx)
    vim.validate({ node = utils.ts_node_spec(vd_node, "variable_declaration") })
    local name = assert(get_node_field_text(vd_node, "name", source))
    local value = vim.trim(assert(get_node_field_text(vd_node, "value", source)))
    value = expand_variables(value, ctx)
    ctx:set_global(name, value)
end

---@param node TSNode
---@param source Source
---@return string lang
---@return string str
local function parse_script(node, source)
    local lang = "javascript"
    local prev_node = utils.ts_upper_node(node)
    if prev_node and prev_node:type() == "comment" and get_node_field_text(prev_node, "name", source) == "lang" then
        local value = get_node_field_text(prev_node, "value", source)
        if value then
            lang = value
        end
    end
    local script_node = assert(node:named_child(0))
    local str = vim.treesitter.get_node_text(script_node, source):sub(3, -3)
    return lang, str
end

---@param node TSNode
---@param source Source
---@param context rest.Context
function parser.parse_pre_request_script(node, source, context)
    local lang, str = parse_script(node, source)
    local ok, script = pcall(require, "rest-nvim.script." .. lang)
    if not ok then
        logger.error(("failed to load script with language '%s'. Can't find script runner client."):format(lang))
        return
    end
    ---@cast script rest.ScriptClient
    script.load_pre_req_hook(str, context)()
end

---@param node TSNode
---@param source Source
---@param context rest.Context
---@return function?
function parser.parse_request_handler(node, source, context)
    local lang, str = parse_script(node, source)
    local ok, script = pcall(require, "rest-nvim.script." .. lang)
    if not ok then
        logger.error(("failed to load script with language '%s'. Can't find script runner client."):format(lang))
        return
    end
    ---@cast script rest.ScriptClient
    return script.load_post_req_hook(str, context)
end

---@param node TSNode
---@param source Source
---@param ctx rest.Context
---@return function?
function parser.parse_redirect_path(node, source, ctx)
    local force = vim.treesitter.get_node_text(node, source):match("^>>!")
    local path = get_node_field_text(node, "path", source)
    if path then
        path = expand_variables(path, ctx)
        return function(res)
            if not res.body then
                return
            end
            logger.debug("save response body to:", path)
            if not force then
                local suffix_idx = 1
                while utils.file_exists(path) do
                    local pathname, pathext = path:match("([^.]+)(.*)")
                    path = ("%s_%d%s"):format(pathname, suffix_idx, pathext)
                    suffix_idx = suffix_idx + 1
                end
            end
            local respfile, openerr = io.open(path, "w+")
            if not respfile then
                local err_msg = string.format("Failed to open response file (%s): %s", path, openerr)
                vim.notify(err_msg, vim.log.levels.ERROR, { title = "rest.nvim" })
                return
            end
            respfile:write(res.body)
            respfile:close()
            logger.debug("response body saved done")
        end
    end
end

---@param source Source
---@return string[]
function parser.get_request_names(source)
    local _, tree = utils.ts_parse_source(source)
    local query = NAMED_REQUEST_QUERY
    local result = {}
    for id, node, _metadata, _match in query:iter_captures(tree:root(), source) do
        local capture_name = query.captures[id]
        if capture_name == "name" then
            table.insert(result, vim.treesitter.get_node_text(node, source))
        end
    end
    return result
end

---@param name string|nil
---@return TSNode?
function parser.get_request_node(name)
    local req_node
    if not name then
        req_node = parser.get_request_node_by_cursor()
        if not req_node then
            logger.error("Failed to find request at cursor position")
            vim.notify(
                "Failed to find request at cursor position. See `:Rest logs` for more info.",
                vim.log.levels.ERROR,
                { title = "rest.nvim" }
            )
            return
        end
    else
        req_node = parser.get_request_node_by_name(name)
        if not req_node then
            logger.error("Failed to find request by name: " .. name)
            vim.notify(
                "Failed to find request by name: " .. name .. ". See `:Rest logs` for more info.",
                vim.log.levels.ERROR,
                { title = "rest.nvim" }
            )
            return
        end
    end
    return req_node
end

---Options for |parser.parse|
---@class ParseOptions
---Keep request-local variables in `ctx` after parsing instead of clearing them, so they
---carry over to the next request parsed with the same context (used by `:Rest run_all`)
---@field preserve_local? boolean

---Parse the request node and create Request object. Returns `nil` if parsing
---failed.
---@param node TSNode Tree-sitter request node
---@param source Source
---@param ctx? rest.Context
---@param opts? ParseOptions Parse options
---@return rest.Request|nil
function parser.parse(node, source, ctx, opts)
    opts = opts or {}

    assert(node:type() == "section")
    assert(not node:has_error())
    local req_node = node:field("request")[1]
    assert(req_node)
    if source == 0 then
        source = vim.api.nvim_get_current_buf()
    end

    ctx = ctx or Context:new()
    -- TODO: note that in-place variables won't be evaluated for raw string due to treesitter limitations
    -- when source is given as raw string
    if type(source) == "number" then
        local start_row = node:range()
        parser.eval_context(source, ctx, start_row)
    end
    local method = get_node_field_text(req_node, "method", source)
    if not method then
        logger.info("no method provided, falling back to 'GET'")
        method = "GET"
    end
    if method == "GRAPHQL" then
        method = "POST"
    end
    -- NOTE: url will be parsed after because in-place variables should be parsed first
    local url

    ---@type string|nil
    local name
    local handlers = {}
    for child, _ in node:iter_children() do
        local child_type = child:type()
        if child_type == "request" then
            url = expand_variables(assert(get_node_field_text(req_node, "url", source)), ctx)
            url = url:gsub("\n%s+", "")
        elseif child_type == "pre_request_script" then
            parser.parse_pre_request_script(child, source, ctx)
            -- won't be a case anymore with latest tree-sitter-http parser. just for backward compatibility
        elseif child_type == "res_handler_script" then
            local handler = parser.parse_request_handler(child, source, ctx)
            if handler then
                table.insert(handlers, handler)
            end
        elseif child_type == "request_separator" then
            name = get_node_field_text(child, "value", source)
        elseif child_type == "comment" and child:field("name")[1] then
            local comment_name = get_node_field_text(child, "name", source)
            local comment_value = get_node_field_text(child, "value", source)
            if comment_name == "name" then
                name = comment_value or name
            elseif comment_name == "prompt" and comment_value then
                local var_name, var_description = comment_value:match("(%S+)%s*(.*)")
                if var_description == "" then
                    var_description = nil
                end
                ---@diagnostic disable-next-line: missing-fields
                local input = nio.ui.input({
                    prompt = (var_description or ("Enter value for `%s`"):format(var_name)) .. ": ",
                    default = ctx:resolve(var_name),
                })
                if input then
                    ctx:set_local(var_name, input)
                end
            end
        elseif child_type == "variable_declaration" then
            parser.parse_variable_declaration(child, source, ctx)
        end
    end
    for child, _ in req_node:iter_children() do
        local child_type = child:type()
        if child_type == "res_handler_script" then
            logger.debug("find request node child:", child_type)
            local handler = parser.parse_request_handler(child, source, ctx)
            if handler then
                table.insert(handlers, handler)
            end
        elseif child_type == "res_redirect" then
            logger.debug("find request node child:", child_type)
            local handler = parser.parse_redirect_path(child, source, ctx)
            if handler then
                table.insert(handlers, handler)
            end
        end
    end
    if not name then
        if type(source) == "number" then
            local filename = vim.api.nvim_buf_get_name(source)
            name = filename:match(".*/%.?(.*).http$") or filename
            name = name .. "#" .. vim.b[source]._rest_nvim_count
            vim.b[source]._rest_nvim_count = vim.b[source]._rest_nvim_count + 1
        end
    end

    local headers = parse_headers(req_node, source, ctx)
    if headers["host"] and vim.startswith(url, "/") then
        local host = headers["host"][1]
        if not host:match("^https?://") then
            local port = host:match(":(%d%d+)$")
            local protocol = "http://"
            if not port or port == "443" then
                protocol = "https://"
            end
            host = protocol .. host
        end
        url = host .. url
        table.remove(headers["host"], 1)
    end

    ---@type string?
    local content_type
    if headers["content-type"] and #headers["content-type"] > 0 then
        content_type = headers["content-type"][1]:match("([^;]+)")
    end
    local body
    local body_node = req_node:field("body")[1]
    if body_node then
        body = parser.parse_body(content_type, body_node, source, ctx)
        if not body then
            logger.error("parsing body failed")
            vim.notify(
                "parsing request body failed. See `:Rest logs` for more info.",
                vim.log.levels.ERROR,
                { title = "rest.nvim" }
            )
            return nil
        end
    end

    ---@type rest.Request
    local req = {
        name = name,
        method = method,
        url = url,
        http_version = get_node_field_text(req_node, "version", source),
        headers = headers,
        cookies = {},
        body = body,
        handlers = handlers,
    }

    if not opts.preserve_local then
        ctx:clear_local()
    end

    jar.load_cookies(req)
    return req
end

return parser
