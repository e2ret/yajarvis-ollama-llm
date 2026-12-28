local function utf8_trunc(s, max_chars)
  if max_chars <= 0 then return s end
  local pos = utf8.offset(s, max_chars + 1)
  if pos then
    return s:sub(1, pos - 1)
  end
  return s
end

local function trim_base(s)
  local u = tostring(s or ""):gsub("/+$", "")
  u = u:gsub("/v1$", "")
  return u
end

local function normalize_tools(tools)
  if type(tools) ~= "table" or #tools == 0 then
    return nil
  end
  local out = {}
  for _, t in ipairs(tools) do
    if type(t) == "table" then
      if type(t["function"]) == "table" then
        table.insert(out, {
          type = "function",
          ["function"] = t["function"],
        })
      elseif t.name then
        table.insert(out, {
          type = "function",
          ["function"] = {
            name = t.name,
            description = t.description or "",
            parameters = t.parameters or { type = "object", properties = {} },
          },
        })
      end
    end
  end
  if #out == 0 then return nil end
  return out
end

local function strip_think(s)
  if type(s) ~= "string" then return "" end
  local cleaned = s:gsub("<think>.-</think>", "")
  cleaned = cleaned:gsub("^%s+", ""):gsub("%s+$", "")
  return cleaned
end

local function call_ha_assist(cmd_text)
  local ha_url = tostring(jarvis.settings.ha_url or ""):gsub("/+$", "")
  local ha_token = tostring(jarvis.settings.ha_token or "")
  if ha_url == "" or ha_token == "" then
    return nil, "Home Assistant не настроен"
  end
  local lang = tostring(jarvis.settings.ha_lang or "ru")
  if lang == "" then lang = "ru" end
  local body = {
    text = tostring(cmd_text or ""),
    language = lang,
  }
  local ok_req, res = pcall(jarvis.fetch, ha_url .. "/api/conversation/process", {
    method = "POST",
    headers = {
      ["Authorization"] = "Bearer " .. ha_token,
      ["Content-Type"] = "application/json",
    },
    body = jarvis.json.encode(body),
    timeout_ms = 8000,
  })
  if not ok_req then
    return nil, "Ошибка сети HA: " .. tostring(res)
  end
  if not res.ok then
    return nil, "HA Assist вернул HTTP " .. tostring(res.status)
  end
  local ok_json, data = pcall(jarvis.json.decode, res.body)
  if not ok_json or type(data) ~= "table" then
    return nil, "Некорректный ответ HA Assist"
  end
  local resp = type(data.response) == "table" and data.response or {}
  local rtype = tostring(resp.response_type or "")
  if rtype == "error" then
    return nil, nil
  end
  local speech = type(resp.speech) == "table" and resp.speech or {}
  local plain = type(speech.plain) == "table" and speech.plain or {}
  local out = tostring(plain.speech or "")
  if out == "" then
    out = "Выполнено."
  end
  return out, nil
end

local function test_ollama()
  local url = trim_base(jarvis.settings.ollama_url)
  if url == "" then
    return "Укажите URL сервера"
  end

  local ok_req, res = pcall(jarvis.fetch, url .. "/v1/models", {
    method = "GET",
    timeout_ms = 5000,
  })
  if ok_req and res.ok then
    local ok_json, data = pcall(jarvis.json.decode, res.body)
    if ok_json and type(data) == "table" and type(data.data) == "table" then
      local names = {}
      for i, m in ipairs(data.data) do
        if i <= 6 and type(m) == "table" and m.id then
          table.insert(names, tostring(m.id))
        end
      end
      if #names > 0 then
        return "Доступна! Модели: " .. table.concat(names, ", ")
      end
      return "Сервер доступен (/v1/models пуст)"
    end
  end

  local ok_tag, res_tag = pcall(jarvis.fetch, url .. "/api/tags", {
    method = "GET",
    timeout_ms = 5000,
  })
  if not ok_tag then
    return "Ошибка сети: " .. tostring(res_tag)
  end
  if not res_tag.ok then
    return "Сервер вернул HTTP " .. tostring(res_tag.status)
  end
  local ok_json, data = pcall(jarvis.json.decode, res_tag.body)
  if not ok_json or type(data) ~= "table" or type(data.models) ~= "table" then
    return "Сервер доступен, но список моделей не распознан"
  end
  local names = {}
  for i, m in ipairs(data.models) do
    if i <= 6 and type(m) == "table" and m.name then
      table.insert(names, tostring(m.name))
    end
  end
  if #names == 0 then
    return "Сервер доступен, но моделей нет"
  end
  return "Доступна! Модели: " .. table.concat(names, ", ")
end

return {
  init = function()
    jarvis.status("Модель: " .. tostring(jarvis.settings.model or "не задана"))
  end,

  configure = function()
    jarvis.status("Модель: " .. tostring(jarvis.settings.model or "не задана"))
  end,

  panel_action = function(req)
    local act = type(req) == "table" and req.action or req
    if act == "test-connection" then
      local msg = test_ollama()
      jarvis.status(msg)
      return { message = msg }
    end
    return { message = "Неизвестное действие" }
  end,

  command = function(text)
    local ha_url = tostring(jarvis.settings.ha_url or "")
    local ha_token = tostring(jarvis.settings.ha_token or "")
    if ha_url == "" or ha_token == "" then
      return nil
    end
    local reply, _ = call_ha_assist(text)
    if reply and reply ~= "" then
      return reply
    end
    return nil
  end,

  chat = function(req)
    local url = trim_base(jarvis.settings.ollama_url)
    local model = tostring(jarvis.settings.model or "")
    if url == "" or model == "" then
      error("Не настроены URL или имя модели Ollama")
    end

    local max_sys = tonumber(jarvis.settings.max_system_chars) or 2500
    local max_hist = tonumber(jarvis.settings.max_history) or 4
    if max_hist < 1 then max_hist = 1 end

    local sys_parts = {}
    local sys_rem = max_sys
    local chat_msgs = {}
    local extra = tostring(jarvis.settings.extra_system or "")
    if extra ~= "" then
      table.insert(sys_parts, extra)
    end

    if type(req) == "table" and type(req.messages) == "table" then
      for _, m in ipairs(req.messages) do
        if type(m) == "table" then
          if m.role == "system" or m.role == "developer" then
            local c = tostring(m.content or "")
            if max_sys > 0 then
              if sys_rem > 0 then
                c = utf8_trunc(c, sys_rem)
                sys_rem = sys_rem - (utf8.len(c) or #c)
                if c ~= "" then table.insert(sys_parts, c) end
              end
            else
              if c ~= "" then table.insert(sys_parts, c) end
            end
          else
            table.insert(chat_msgs, m)
          end
        end
      end
    end

    local messages = {}
    local total_chars = 0
    if #sys_parts > 0 then
      local sys_text = table.concat(sys_parts, "\n")
      if max_sys > 0 then
        sys_text = utf8_trunc(sys_text, max_sys)
      end
      total_chars = total_chars + (utf8.len(sys_text) or #sys_text)
      table.insert(messages, { role = "system", content = sys_text })
    end
    local start_idx = 1
    if #chat_msgs > max_hist then
      start_idx = #chat_msgs - max_hist + 1
    end
    for i = start_idx, #chat_msgs do
      local cm = chat_msgs[i]
      local mc = tostring(cm.content or "")
      local limit = (i < #chat_msgs) and 500 or 1500
      if (utf8.len(mc) or #mc) > limit then
        mc = utf8_trunc(mc, limit)
      end
      total_chars = total_chars + (utf8.len(mc) or #mc)
      table.insert(messages, { role = cm.role, content = mc })
    end
    jarvis.log("ollama-llm: msgs=" .. tostring(#messages) .. " chars=" .. tostring(total_chars))

    local payload = {
      model = model,
      messages = messages,
      max_tokens = 256,
      stream = false,
    }
    local tools_list = {}
    if jarvis.settings.enable_tools ~= false then
      local ext_tools = normalize_tools(type(req) == "table" and req.tools or nil)
      if ext_tools then
        for _, t in ipairs(ext_tools) do
          table.insert(tools_list, t)
        end
      end
    end
    if #tools_list > 0 then
      payload.tools = tools_list
    end

    local timeout_ms = (tonumber(jarvis.settings.timeout_sec) or 18) * 1000
    if timeout_ms < 5000 then timeout_ms = 5000 end
    if timeout_ms > 24000 then timeout_ms = 24000 end

    local ok_req, res = pcall(jarvis.fetch, url .. "/v1/chat/completions", {
      method = "POST",
      headers = {
        ["Content-Type"] = "application/json",
      },
      body = jarvis.json.encode(payload),
      timeout_ms = timeout_ms,
    })
    if not ok_req then
      error("Ошибка запроса к Ollama: " .. tostring(res))
    end
    if not res.ok then
      error("Ollama вернула HTTP " .. tostring(res.status) .. ": " .. tostring(res.body or ""))
    end

    local ok_json, data = pcall(jarvis.json.decode, res.body)
    if not ok_json or type(data) ~= "table" or type(data.choices) ~= "table" or not data.choices[1] then
      error("Некорректный ответ от Ollama")
    end

    local msg = data.choices[1].message or {}
    local text = strip_think(msg.content or "")

    local out_calls = nil
    if type(msg.tool_calls) == "table" and #msg.tool_calls > 0 then
      out_calls = {}
      for i, tc in ipairs(msg.tool_calls) do
        if type(tc) == "table" then
          local fn = type(tc["function"]) == "table" and tc["function"] or tc
          local fname = tostring(fn.name or "")
          local args_tbl = type(fn.arguments) == "table" and fn.arguments or nil
          local args_str = "{}"
          if args_tbl then
            args_str = jarvis.json.encode(args_tbl)
          elseif type(fn.arguments) == "string" and fn.arguments ~= "" then
            args_str = fn.arguments
            local ok_a, dec = pcall(jarvis.json.decode, args_str)
            if ok_a and type(dec) == "table" then
              args_tbl = dec
            end
          end

          if fname == "ha_command" and ha_enabled then
            local cmd_text = args_tbl and tostring(args_tbl.text or "") or ""
            if cmd_text ~= "" then
              local ha_reply, ha_err = call_ha_assist(cmd_text)
              if ha_reply then
                return ha_reply
              end
              return tostring(ha_err or "Не удалось выполнить команду в Home Assistant")
            end
          end

          table.insert(out_calls, {
            id = tostring(tc.id or ("call_" .. tostring(i))),
            name = fname,
            arguments = args_str,
          })
        end
      end
    end

    if out_calls and #out_calls > 0 then
      return {
        text = text,
        tool_calls = out_calls,
      }
    end
    return text
  end,
}
