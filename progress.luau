local M = {}
local MAX_COUNT = 9007199254740991
local MAX_STEPS = 3
-- The visible label is 180 codepoints; keep one extra to preserve the old trim.
local MAX_LABEL_CHARS = 181

local function count(value)
	return type(value) == "number" and value >= 0 and value <= MAX_COUNT and value % 1 == 0
end

local function plain(value, limit)
	if type(value) == "string" then
		if limit then
			local stop = utf8.offset(value, limit + 1)
			if stop then return string.sub(value, 1, stop - 1) end
		end
		return value
	end
	if type(value) ~= "table" then return "" end
	local out = {}
	local chars = 0
	for _, span in value do
		if type(span) == "table" and type(span.t) == "string" then
			local text = span.t
			if limit then
				local remaining = limit - chars
				if remaining <= 0 then break end
				local stop = utf8.offset(text, remaining + 1)
				if stop then text = string.sub(text, 1, stop - 1) end
				chars += utf8.len(text) or 0
				if text ~= "" then table.insert(out, text) end
				if chars >= limit then break end
			else
				table.insert(out, text)
			end
		end
	end
	return table.concat(out)
end

local function append_step(steps, step)
	local n = #steps
	if n < MAX_STEPS then
		steps[n + 1] = step
	else
		steps[1], steps[2], steps[3] = steps[2], steps[3], step
	end
end

-- A transcript read carries hundreds of messages with dozens of tools each, but a card shows only the
-- last three steps. Extracting every tool label (utf8 + span walk) burned 150-500 ms of Lua and tripped
-- the timer budget, so tools are kept raw in a three-entry ring and only the survivors are labelled.
local function step_of(tool)
	local label = plain(tool.intent, MAX_LABEL_CHARS)
	if label == "" then label = plain(tool.target, MAX_LABEL_CHARS) end
	if label == "" then label = plain(tool.title, MAX_LABEL_CHARS) end
	if label == "" then label = plain(tool.name, MAX_LABEL_CHARS) end
	label = string.match(label, "[^\n]+") or ""
	local stop = utf8.offset(label, MAX_LABEL_CHARS)
	if stop then label = string.sub(label, 1, stop - 1) end
	if label == "" then return nil end
	local failed = tool.status == "error" or tool.status == "failed" or tool.tone == "error" or tool.tone == "bad"
	local done = tool.status == "done" or tool.status == "success" or tool.status == "completed"
	return {
		label=label, key=if type(tool.key) == "string" then tool.key else nil,
		tool=if type(tool.name) == "string" then tool.name else nil,
		status=if failed then "failed" elseif done then "done" elseif tool.status == "running" then "running" else "unknown",
	}
end

local function materialize(ring)
	local steps = {}
	for _, tool in ring do
		local step = step_of(tool)
		if step then append_step(steps, step) end
	end
	return steps
end

function M.scan(messages, previous, state)
	local todo, prior_steps
	local response=if type(previous)=="table" then previous.response else nil
	if type(previous) == "table" then
		local prior = previous.todo
		if type(prior) == "table" and count(prior.done) and count(prior.total) and prior.total > 0 and prior.done <= prior.total then
			todo = {done=prior.done,total=prior.total}
		end
		prior_steps = {}
		if type(previous.steps) == "table" then
			for _, step in previous.steps do
				local status = if type(step) == "table" then step.status else nil
				if type(step) == "table" and type(step.label) == "string" and step.label ~= ""
					and (status == "failed" or status == "done" or status == "running" or status == "unknown") then
					append_step(prior_steps, {label=step.label, key=if type(step.key) == "string" then step.key else nil, tool=if type(step.tool) == "string" then step.tool else nil, status=status})
				end
			end
		end
	end
	local ring = {}
	local recent_ring -- raw tools of the latest earlier turn that had any, shown by an idle card whose newest turn used no tools
	local reset = false
	if type(messages) == "table" then
		for _, message in messages do
			if type(message) == "table" then
				if message.role == "user" then
					-- A todo list is session state: a mid-run steer must not wipe it. Only a
					-- finished list is dropped when the next prompt starts new work.
					if todo and todo.done >= todo.total then todo = nil end
					if #ring > 0 then recent_ring = {ring[1], ring[2], ring[3]} end
					-- A working agent also receives mid-run steers; those must not blank the
					-- live steps. A prompt after idle still starts a fresh tool history.
					if state ~= "working" then
						ring, reset, response = {}, true, nil
					end
				end
				if message.role == "assistant" and type(message.text)=="string" and message.text~="" then
					response=message.text
					local stop=utf8.offset(response,401)
					if stop then response=string.sub(response,1,stop-1) .. "…" end
				end
				if type(message.tools) == "table" then
					for _, tool in message.tools do
						if type(tool) == "table" then
							if tool.name == "todo" then
								local done, total = string.match(plain(tool.target), "^(%d+)/(%d+)$")
								if done and total then
									local d, t = tonumber(done), tonumber(total)
									if count(d) and count(t) and t > 0 and d <= t then todo = {done=d,total=t} end
								end
							else
								local n = #ring
								if n < MAX_STEPS then
									ring[n + 1] = tool
								else
									ring[1], ring[2], ring[3] = ring[2], ring[3], tool
								end
							end
						end
					end
				end
			end
		end
	end
	local steps = materialize(ring)
	if #steps == 0 and not reset then steps = prior_steps or {} end
	-- Only an idle card with no steps in its newest turn shows the previous turn's steps.
	local recent = if #steps == 0 and recent_ring then materialize(recent_ring) else nil
	return {todo=todo,steps=steps,response=response,recent_steps=recent}
end

-- Prefer the latest visible native todo summary, including the composer summary.
function M.from_view(root)
 local todo,visited=nil,0
 local function walk(node,depth)
  if type(node)~="table" or depth>64 or visited>=5000 then return end
  visited+=1
  local name=node.name
  if type(name)=="string" then
   local done,total=string.match(name,"^Todos, (%d+) of (%d+) done$")
   if not done then done,total=string.match(name,"^Todo, (%d+)/(%d+)") end
   local d,t=tonumber(done),tonumber(total)
   if count(d) and count(t) and t>0 and d<=t then todo={done=d,total=t} end
  end
  for _,child in node.children or {} do walk(child,depth+1) end
 end
 walk(root,0)
 return todo
end
function M.sample(messages,previous,state,native_view,todo_override)
 local result=M.scan(messages,previous,state)
 if todo_override then result.todo=todo_override end
 if state=="idle" and #result.steps==0 and result.recent_steps and #result.recent_steps>0 then result.steps=result.recent_steps end
 result.recent_steps=nil
 local native=M.from_view(native_view)
 if native then result.todo=native end
 if type(previous)=="table" then
  -- A todo list is session state, but the transcript read only carries the last 60 messages: keep the list
  -- once the tool call that set it scrolls out of that window. A finished list is dropped when a new user
  -- turn is in the window, and a new todo call replaces it.
  if not result.todo and previous.todo then
   local new_turn=false
   if type(messages)=="table" then
    for _, message in messages do if type(message)=="table" and message.role=="user" then new_turn=true; break end end
   end
   local todo=previous.todo
   if todo.done<todo.total or not new_turn then result.todo=todo end
  end
  if state=="idle" and #result.steps==0 then result.steps=previous.steps or {} end
 end
 return result
end

-- Earliest due read wins across all hosts. State priority alone can keep
-- idle or newly discovered agents unread while several agents are running.
function M.next_read(records,now,focused)
 local pick,deadline,priority
 for pane,record in records do
  local due=if record.read_at==-math.huge then -math.huge elseif record.dirty then record.read_at else record.read_at+(if record.state=="working" or #(record.subagents or {})>0 then 3000 else 15000)
  local rank=if pane==focused then 0 elseif record.state=="waiting_input" then 1 elseif record.state=="working" then 2 else 3
  if due<=now and (not pick or due<deadline or (due==deadline and rank<priority)) then
   pick,deadline,priority=pane,due,rank
  end
 end
 return pick
end

function M.visible_todo(snapshot,state,completed_at,now)
 local todo=type(snapshot)=="table" and snapshot.todo
 if not todo then return nil end
 if (state=="idle" or state=="done") and todo.done==todo.total
  and type(completed_at)=="number" and type(now)=="number" and now-completed_at>=600000 then return nil end
 return todo
end
return M
