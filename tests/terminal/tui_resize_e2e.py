#!/usr/bin/env python3
"""Real TUI resize matrix, CJK wide-char folding, and config parity E2E."""

import json
import os
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BIN = os.environ["MARE_BIN"]

FIXTURE_INIT = """return {
\tname = "terminal-tui-matrix",
\tinject = { "llm" },
\ttags = { "provider" },
\tapply = function(ctx)
\t\tlocal turn, id = 0, nil
\t\tlocal function prior(req, name)
\t\t\tfor i = #req.messages, 1, -1 do
\t\t\t\tlocal m = req.messages[i]
\t\t\t\tif m.role == "tool_result" and m.tool_name == name then
\t\t\t\t\tlocal raw = ""
\t\t\t\t\tfor _, block in ipairs(m.content or {}) do
\t\t\t\t\t\tif block.type == "text" then
\t\t\t\t\t\t\traw = raw .. block.text
\t\t\t\t\t\tend
\t\t\t\t\tend
\t\t\t\t\treturn m, mare.json.decode(raw), raw
\t\t\t\tend
\t\t\tend
\t\tend
\t\tctx.llm:register_provider({
\t\t\tprovider = "terminal-matrix",
\t\t\tdefault_model = "flow",
\t\t\tis_configured = function()
\t\t\t\treturn true
\t\t\tend,
\t\t\tmodels = { { model_id = "flow", name = "Terminal Matrix", context_window = 100000, max_output = 4096 } },
\t\t\tstream = function(req, sink)
\t\t\t\tturn = turn + 1
\t\t\t\tlocal name, args
\t\t\t\tif turn == 1 then
\t\t\t\t\tname, args = "terminal_open", { name = "matrix" }
\t\t\t\telseif turn == 2 then
\t\t\t\t\tlocal _, val = prior(req, "terminal_open")
\t\t\t\t\tid = assert(val.session_id)
\t\t\t\t\tname, args = "terminal_send", {
\t\t\t\t\t\tsession_id = id,
\t\t\t\t\t\ttext = "for i in $(seq 1 25); do printf 'LINE-%02d 中文宽字符 🌊\\\\n' \\"$i\\"; done",
\t\t\t\t\t\twait_ms = 2000,
\t\t\t\t\t}
\t\t\t\telseif turn == 3 then
\t\t\t\t\tname, args = "terminal_close", { session_id = id }
\t\t\t\telse
\t\t\t\t\tlocal report = mare.env("TERMINAL_MATRIX_REPORT")
\t\t\t\t\tif report then
\t\t\t\t\t\tmare.fs.write(report, mare.json.encode({ ok = true }))
\t\t\t\t\tend
\t\t\t\t\tsink({ type = "text_delta", delta = "tui resize matrix complete" })
\t\t\t\t\treturn {
\t\t\t\t\t\trole = "assistant",
\t\t\t\t\t\tcontent = { { type = "text", text = "tui resize matrix complete" } },
\t\t\t\t\t\tstop_reason = "stop",
\t\t\t\t\t}
\t\t\t\tend
\t\t\t\tlocal call_id = "matrix-" .. turn
\t\t\t\tsink({ type = "tool_call_start", tool_call_id = call_id, name = name })
\t\t\t\treturn {
\t\t\t\t\trole = "assistant",
\t\t\t\t\tcontent = { { type = "tool_call", id = call_id, name = name, arguments = args } },
\t\t\t\t\tstop_reason = "tool_use",
\t\t\t\t}
\t\t\tend,
\t\t})
\tend,
}
"""

BG_CHECK_INIT = """return {
\tname = "terminal-bg-check",
\tinject = { "tools" },
\tapply = function(ctx)
\t\tctx:on("app/ready", function()
\t\t\tlocal report = mare.env("TERMINAL_BG_REPORT")
\t\t\tif not report then
\t\t\t\treturn
\t\t\tend
\t\t\tlocal function find_def(name)
\t\t\t\tfor _, d in ipairs(ctx.tools:definitions() or {}) do
\t\t\t\t\tif d.name == name then
\t\t\t\t\t\treturn d
\t\t\t\t\tend
\t\t\t\tend
\t\t\t\treturn nil
\t\t\tend
\t\t\tlocal function assert_disabled()
\t\t\t\tlocal send_tool = assert(ctx.tools:get("terminal_send"))
\t\t\t\tassert(
\t\t\t\t\tsend_tool.parameters.properties.run_in_background == nil,
\t\t\t\t\t"run_in_background schema must be hidden when disabled"
\t\t\t\t)
\t\t\t\tlocal send_decl = assert(find_def("terminal_send"))
\t\t\t\tassert(
\t\t\t\t\tsend_decl.parameters.properties.run_in_background == nil,
\t\t\t\t\t"terminal_send declaration must hide run_in_background when disabled"
\t\t\t\t)
\t\t\t\tlocal opened = ctx.tools:execute(
\t\t\t\t\t{ id = "bg-open-" .. mare.crypto.uuid(), name = "terminal_open", arguments = { name = "bg-off" } },
\t\t\t\t\t{}
\t\t\t\t)
\t\t\t\tassert(not opened.is_error, opened.content)
\t\t\t\tlocal denied = ctx.tools:execute({
\t\t\t\t\tid = "bg-deny-" .. mare.crypto.uuid(),
\t\t\t\t\tname = "terminal_send",
\t\t\t\t\targuments = {
\t\t\t\t\t\tsession_id = opened.details.session_id,
\t\t\t\t\t\ttext = "echo nope",
\t\t\t\t\t\trun_in_background = true,
\t\t\t\t\t},
\t\t\t\t}, {})
\t\t\t\tassert(denied.is_error and denied.refused, "run_in_background=true must be rejected when disabled")
\t\t\t\tassert(
\t\t\t\t\ttostring(denied.content):find("Invalid arguments:", 1, true),
\t\t\t\t\t"expected schema Invalid arguments refusal, got: " .. tostring(denied.content)
\t\t\t\t)
\t\t\t\tlocal closed = ctx.tools:execute({
\t\t\t\t\tid = "bg-close-" .. mare.crypto.uuid(),
\t\t\t\t\tname = "terminal_close",
\t\t\t\t\targuments = { session_id = opened.details.session_id },
\t\t\t\t}, {})
\t\t\t\tassert(not closed.is_error and closed.details.stopped)
\t\t\tend
\t\t\tlocal ok, err = pcall(function()
\t\t\t\tif mare.env("TERMINAL_EXPECT_HIDDEN") == "1" then
\t\t\t\t\tassert_disabled()
\t\t\t\telse
\t\t\t\t\tlocal opened = ctx.tools:execute(
\t\t\t\t\t\t{ id = "bg-1", name = "terminal_open", arguments = { name = "bg-off" } },
\t\t\t\t\t\t{}
\t\t\t\t\t)
\t\t\t\t\tassert(not opened.is_error, opened.content)
\t\t\t\t\tlocal denied = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-2",
\t\t\t\t\t\tname = "terminal_send",
\t\t\t\t\t\targuments = {
\t\t\t\t\t\t\tsession_id = opened.details.session_id,
\t\t\t\t\t\t\ttext = "echo nope",
\t\t\t\t\t\t\trun_in_background = true,
\t\t\t\t\t\t},
\t\t\t\t\t}, {})
\t\t\t\t\tassert(denied.is_error, "run_in_background=true must be rejected when disabled")
\t\t\t\t\tassert(
\t\t\t\t\t\ttostring(denied.content):find("Background send requires the jobs service", 1, true),
\t\t\t\t\t\t"expected missing jobs refusal, got: " .. tostring(denied.content)
\t\t\t\t\t)
\t\t\t\t\tlocal closed = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-3",
\t\t\t\t\t\tname = "terminal_close",
\t\t\t\t\t\targuments = { session_id = opened.details.session_id },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not closed.is_error and closed.details.stopped)
\t\t\t\tend
\t\t\t\tif mare.env("TERMINAL_TEST_RUNTIME_TOGGLE") == "1" then
\t\t\t\t\tmare.plugin("terminals", { enable_run_in_background = true })
\t\t\t\t\tlocal send_tool = assert(ctx.tools:get("terminal_send"))
\t\t\t\t\tassert(
\t\t\t\t\t\tsend_tool.parameters.properties.run_in_background ~= nil,
\t\t\t\t\t\t"run_in_background schema must appear after enabling"
\t\t\t\t\t)
\t\t\t\t\tassert(
\t\t\t\t\t\tsend_tool.parameters.properties.sandbox_permissions ~= nil
\t\t\t\t\t\t\tand send_tool.parameters.properties.justification ~= nil,
\t\t\t\t\t\t"terminal_send must keep permission escalation parameters after reload"
\t\t\t\t\t)
\t\t\t\t\tlocal send_decl = assert(find_def("terminal_send"))
\t\t\t\t\tassert(
\t\t\t\t\t\tsend_decl.parameters.properties.run_in_background ~= nil,
\t\t\t\t\t\t"terminal_send declaration must expose run_in_background after enabling"
\t\t\t\t\t)
\t\t\t\t\tlocal opened = ctx.tools:execute(
\t\t\t\t\t\t{ id = "bg-on-open", name = "terminal_open", arguments = { name = "bg-on" } },
\t\t\t\t\t\t{}
\t\t\t\t\t)
\t\t\t\t\tassert(not opened.is_error, opened.content)
\t\t\t\t\tlocal allowed = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-on-send",
\t\t\t\t\t\tname = "terminal_send",
\t\t\t\t\t\targuments = {
\t\t\t\t\t\t\tsession_id = opened.details.session_id,
\t\t\t\t\t\t\ttext = "echo bg-ok",
\t\t\t\t\t\t\trun_in_background = true,
\t\t\t\t\t\t},
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not allowed.is_error, allowed.content)
\t\t\t\t\tassert(allowed.details.wait_reason == "background", mare.json.encode(allowed.details))
\t\t\t\t\tlocal done_out = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-on-wait",
\t\t\t\t\t\tname = "job_output",
\t\t\t\t\t\targuments = { job_id = allowed.details.job_id, wait = true, timeout_ms = 2000 },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not done_out.is_error, done_out.content)
\t\t\t\t\tassert(done_out.content:find("bg-ok", 1, true), done_out.content)
\t\t\t\t\tlocal closed = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-on-close",
\t\t\t\t\t\tname = "terminal_close",
\t\t\t\t\t\targuments = { session_id = opened.details.session_id },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not closed.is_error and closed.details.stopped)

\t\t\t\t\t-- Start a long-running background job plus an unconfirmed-stop backend job, then reload terminals while active.
\t\t\t\t\tlocal unconf_real_pty = nil
\t\t\t\t\tlocal terms_svc = ctx:get("terminals")
\t\t\t\t\tif terms_svc and type(terms_svc.register) == "function" then
\t\t\t\t\t\tterms_svc:register("unconfirmed-stop", {
\t\t\t\t\t\t\tshell = "bash",
\t\t\t\t\t\t\topen = function(opts)
\t\t\t\t\t\t\t\tlocal pty_opts = {}
\t\t\t\t\t\t\t\tfor k, v in pairs(opts) do
\t\t\t\t\t\t\t\t\tpty_opts[k] = v
\t\t\t\t\t\t\t\tend
\t\t\t\t\t\t\t\tpty_opts.cmd = assert(mare.proc.which("bash"))
\t\t\t\t\t\t\t\tpty_opts.args = { "--noprofile", "--norc", "-i" }
\t\t\t\t\t\t\t\tlocal real_pty = mare.pty.spawn(pty_opts)
\t\t\t\t\t\t\t\tunconf_real_pty = real_pty
\t\t\t\t\t\t\t\tlocal proxy = {}
\t\t\t\t\t\t\t\tfor _, m in ipairs({ "write", "read_text", "view", "page", "foreground", "exit_status", "try_wait", "kill", "signal" }) do
\t\t\t\t\t\t\t\t\tproxy[m] = function(_, ...)
\t\t\t\t\t\t\t\t\t\treturn real_pty[m](real_pty, ...)
\t\t\t\t\t\t\t\t\tend
\t\t\t\t\t\t\t\tend
\t\t\t\t\t\t\t\tfunction proxy:stop(stop_opts)
\t\t\t\t\t\t\t\t\tpcall(real_pty.stop, real_pty, stop_opts or { grace_ms = 50 })
\t\t\t\t\t\t\t\t\treturn { stopped = false, stop_unconfirmed = true }
\t\t\t\t\t\t\t\tend
\t\t\t\t\t\t\t\treturn proxy
\t\t\t\t\t\t\tend,
\t\t\t\t\t\t})
\t\t\t\t\tend
\t\t\t\t\tlocal active_open = ctx.tools:execute(
\t\t\t\t\t\t{ id = "bg-active-open", name = "terminal_open", arguments = { name = "bg-active" } },
\t\t\t\t\t\t{}
\t\t\t\t\t)
\t\t\t\t\tassert(not active_open.is_error, active_open.content)
\t\t\t\t\tlocal active_sid = active_open.details.session_id
\t\t\t\t\tlocal active_send = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-active-send",
\t\t\t\t\t\tname = "terminal_send",
\t\t\t\t\t\targuments = {
\t\t\t\t\t\t\tsession_id = active_sid,
\t\t\t\t\t\t\ttext = "sleep 30",
\t\t\t\t\t\t\trun_in_background = true,
\t\t\t\t\t\t},
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not active_send.is_error, active_send.content)
\t\t\t\t\tlocal active_job_id = assert(active_send.details.job_id)

\t\t\t\t\tlocal unconf_open = ctx.tools:execute(
\t\t\t\t\t\t{ id = "bg-unconf-open", name = "terminal_open", arguments = { name = "bg-unconf", type = "unconfirmed-stop" } },
\t\t\t\t\t\t{
\t\t\t\t\t\t\tapprove = function()
\t\t\t\t\t\t\t\treturn { decision = "allow" }
\t\t\t\t\t\t\tend,
\t\t\t\t\t\t}
\t\t\t\t\t)
\t\t\t\t\tassert(not unconf_open.is_error, unconf_open.content)
\t\t\t\t\tlocal unconf_send = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-unconf-send",
\t\t\t\t\t\tname = "terminal_send",
\t\t\t\t\t\targuments = {
\t\t\t\t\t\t\tsession_id = unconf_open.details.session_id,
\t\t\t\t\t\t\ttext = "sleep 30",
\t\t\t\t\t\t\trun_in_background = true,
\t\t\t\t\t\t},
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not unconf_send.is_error, unconf_send.content)
\t\t\t\t\tlocal unconf_job_id = assert(unconf_send.details.job_id)

\t\t\t\t\tlocal before_list = ctx.tools:execute({ id = "bg-jobs-before", name = "job_list", arguments = {} }, {})
\t\t\t\t\tassert(not before_list.is_error and before_list.content:find(active_job_id, 1, true), before_list.content)
\t\t\t\t\tassert(before_list.content:find(unconf_job_id, 1, true), before_list.content)
\t\t\t\t\tassert(before_list.content:find("running", 1, true), before_list.content)

\t\t\t\t\tmare.plugin("terminals", { enable_run_in_background = false })
\t\t\t\t\tlocal post_send = assert(ctx.tools:get("terminal_send"))
\t\t\t\t\tassert(
\t\t\t\t\t\tpost_send.parameters.properties.sandbox_permissions ~= nil
\t\t\t\t\t\t\tand post_send.parameters.properties.justification ~= nil,
\t\t\t\t\t\t"terminal_send must keep permission escalation parameters after reload to false"
\t\t\t\t\t)
\t\t\t\t\t-- Old session_id must be invalid and terminal_list empty after reload.
\t\t\t\t\tlocal listed = ctx.tools:execute({ id = "bg-list-after", name = "terminal_list", arguments = {} }, {})
\t\t\t\t\tassert(not listed.is_error and #listed.details.sessions == 0, mare.json.encode(listed.details))
\t\t\t\t\tlocal stale_read = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-stale-read",
\t\t\t\t\t\tname = "terminal_read",
\t\t\t\t\t\targuments = { session_id = active_sid },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(stale_read.is_error and tostring(stale_read.content):find("Unknown or expired terminal", 1, true))

\t\t\t\t\t-- Poll job_list BEFORE calling job_output() (which calls sync_exited) so the independent
\t\t\t\t\t-- jobs watcher + stop_handle must settle autonomously.
\t\t\t\t\tlocal jobs_settled, last_list_text = false, ""
\t\t\t\t\tlocal function find_job_line(text, job_id)
\t\t\t\t\t\tfor line in text:gmatch("[^\\n]+") do
\t\t\t\t\t\t\tif line:find(job_id, 1, true) then
\t\t\t\t\t\t\t\treturn line
\t\t\t\t\t\t\tend
\t\t\t\t\t\tend
\t\t\t\t\t\treturn nil
\t\t\t\t\tend
\t\t\t\t\tlocal settle_deadline = mare.task.clock() + 3000
\t\t\t\t\twhile mare.task.clock() < settle_deadline do
\t\t\t\t\t\tlocal jl = ctx.tools:execute({ id = "bg-poll-" .. mare.crypto.uuid(), name = "job_list", arguments = {} }, {})
\t\t\t\t\t\tassert(not jl.is_error, jl.content)
\t\t\t\t\t\tlast_list_text = jl.content
\t\t\t\t\t\tlocal l_active = find_job_line(jl.content, active_job_id) or ""
\t\t\t\t\t\tlocal l_unconf = find_job_line(jl.content, unconf_job_id) or ""
\t\t\t\t\t\tif l_active ~= "" and l_unconf ~= "" and not l_active:find("running", 1, true) and not l_unconf:find("running", 1, true) and l_unconf:find("stop_unconfirmed", 1, true) then
\t\t\t\t\t\t\tjobs_settled = true
\t\t\t\t\t\t\tbreak
\t\t\t\t\t\tend
\t\t\t\t\t\tmare.task.sleep(20)
\t\t\t\t\tend
\t\t\t\t\tassert(jobs_settled, "jobs watcher/stop_handle did not settle autonomously: " .. last_list_text)
\t\t\t\t\tlocal active_line = assert(find_job_line(last_list_text, active_job_id), last_list_text)
\t\t\t\t\tlocal unconf_line = assert(find_job_line(last_list_text, unconf_job_id), last_list_text)
\t\t\t\t\tlocal function has_cancel_text(text)
\t\t\t\t\t\treturn text:find("cancelled", 1, true) ~= nil or text:find("killed", 1, true) ~= nil
\t\t\t\t\tend
\t\t\t\t\tassert(not active_line:find("completed", 1, true) and has_cancel_text(active_line), active_line)
\t\t\t\t\tassert(not unconf_line:find("completed", 1, true) and has_cancel_text(unconf_line) and unconf_line:find("stop_unconfirmed", 1, true), unconf_line)

\t\t\t\t\tlocal jobs_svc = ctx:get("jobs")
\t\t\t\t\tif jobs_svc and type(jobs_svc.list) == "function" then
\t\t\t\t\t\tlocal found_active, found_unconf = nil, nil
\t\t\t\t\t\tfor _, item in ipairs(jobs_svc:list().data or {}) do
\t\t\t\t\t\t\tif item.job_id == active_job_id then
\t\t\t\t\t\t\t\tfound_active = item
\t\t\t\t\t\t\telseif item.job_id == unconf_job_id then
\t\t\t\t\t\t\t\tfound_unconf = item
\t\t\t\t\t\t\tend
\t\t\t\t\t\tend
\t\t\t\t\t\tassert(found_active and found_active.status == "cancelled", mare.json.encode(found_active))
\t\t\t\t\t\tassert(found_unconf and found_unconf.status == "cancelled" and found_unconf.stop_unconfirmed == true, mare.json.encode(found_unconf))
\t\t\t\t\tend

\t\t\t\t\tlocal job_out = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-job-after",
\t\t\t\t\t\tname = "job_output",
\t\t\t\t\t\targuments = { job_id = active_job_id, wait = true, timeout_ms = 2000 },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not job_out.is_error, job_out.content)
\t\t\t\t\tassert(job_out.content:find("status: cancelled", 1, true) or job_out.content:find("status: killed", 1, true), job_out.content)

\t\t\t\t\tlocal unconf_out = ctx.tools:execute({
\t\t\t\t\t\tid = "bg-unconf-after",
\t\t\t\t\t\tname = "job_output",
\t\t\t\t\t\targuments = { job_id = unconf_job_id, wait = true, timeout_ms = 2000 },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not unconf_out.is_error, unconf_out.content)
\t\t\t\t\tassert(unconf_out.content:find("stop_unconfirmed", 1, true), unconf_out.content)
\t\t\t\t\tif unconf_real_pty then
\t\t\t\t\t\tpcall(unconf_real_pty.stop, unconf_real_pty, { grace_ms = 100 })
\t\t\t\t\tend

\t\t\t\t\tassert_disabled()
\t\t\t\tend
\t\t\tend)
\t\t\tmare.fs.write(report, mare.json.encode({ ok = ok, error = not ok and tostring(err) or nil }))
\t\tend)
\tend,
}
"""

BUSY_RELOAD_INIT = """return {
\tname = "terminal-busy-reload",
\tinject = { "tools", "llm" },
\ttags = { "provider" },
\tapply = function(ctx)
\t\tlocal turn, busy_checked, retry_checked = 0, false, false
\t\tlocal function find_def(name)
\t\t\tfor _, d in ipairs(ctx.tools:definitions() or {}) do
\t\t\t\tif d.name == name then
\t\t\t\t\treturn d
\t\t\t\tend
\t\t\tend
\t\t\treturn nil
\t\tend
\t\tctx.tools:register("busy_retry_check", {
\t\t\tdescription = "Retry same-value enable_run_in_background=false once reload gate is free.",
\t\t\tside_effect = "external",
\t\t\tparameters = { type = "object", properties = {}, additionalProperties = false },
\t\t\texecute = function()
\t\t\t\tassert(busy_checked, "stream turn 1 must attempt busy reload first")
\t\t\t\t-- Reload gate is released during tool execution: same-value retry must succeed and converge.
\t\t\t\tmare.plugin("terminals", { enable_run_in_background = false })
\t\t\t\tlocal send_tool = assert(ctx.tools:get("terminal_send"))
\t\t\t\tassert(
\t\t\t\t\tsend_tool.parameters.properties.run_in_background == nil,
\t\t\t\t\t"run_in_background must disappear after same-value retry reload"
\t\t\t\t)
\t\t\t\tassert(
\t\t\t\t\tsend_tool.parameters.properties.sandbox_permissions ~= nil
\t\t\t\t\t\tand send_tool.parameters.properties.justification ~= nil,
\t\t\t\t\t"terminal_send must keep permission escalation parameters after retry reload"
\t\t\t\t)
\t\t\t\tlocal send_decl = assert(find_def("terminal_send"))
\t\t\t\tassert(
\t\t\t\t\tsend_decl.parameters.properties.run_in_background == nil,
\t\t\t\t\t"terminal_send declaration must hide run_in_background after retry reload"
\t\t\t\t)
\t\t\t\tlocal opened = ctx.tools:execute(
\t\t\t\t\t{ id = "retry-open", name = "terminal_open", arguments = { name = "retry-off" } },
\t\t\t\t\t{}
\t\t\t\t)
\t\t\t\tassert(not opened.is_error, opened.content)
\t\t\t\tlocal denied = ctx.tools:execute({
\t\t\t\t\tid = "retry-deny",
\t\t\t\t\tname = "terminal_send",
\t\t\t\t\targuments = {
\t\t\t\t\t\tsession_id = opened.details.session_id,
\t\t\t\t\t\ttext = "echo nope",
\t\t\t\t\t\trun_in_background = true,
\t\t\t\t\t},
\t\t\t\t}, {})
\t\t\t\tassert(denied.is_error and denied.refused, "run_in_background=true must be rejected after retry")
\t\t\t\tassert(
\t\t\t\t\ttostring(denied.content):find("Invalid arguments:", 1, true),
\t\t\t\t\t"expected Invalid arguments refusal, got: " .. tostring(denied.content)
\t\t\t\t)
\t\t\t\tlocal closed = ctx.tools:execute({
\t\t\t\t\tid = "retry-close",
\t\t\t\t\tname = "terminal_close",
\t\t\t\t\targuments = { session_id = opened.details.session_id },
\t\t\t\t}, {})
\t\t\t\tassert(not closed.is_error and closed.details.stopped)
\t\t\t\tretry_checked = true
\t\t\t\treturn { content = "retry_ok" }
\t\t\tend,
\t\t})
\t\tctx.llm:register_provider({
\t\t\tprovider = "terminal-busy",
\t\t\tdefault_model = "flow",
\t\t\tis_configured = function()
\t\t\t\treturn true
\t\t\tend,
\t\t\tmodels = { { model_id = "flow", name = "Terminal Busy", context_window = 100000, max_output = 4096 } },
\t\t\tstream = function(_, sink)
\t\t\t\tturn = turn + 1
\t\t\t\tif turn == 1 then
\t\t\t\t\t-- Reload gate is held during streaming: write commits config=false while reload fails.
\t\t\t\t\tlocal ok_w, err_w = pcall(mare.plugin, "terminals", { enable_run_in_background = false })
\t\t\t\t\tassert(not ok_w, "reload during active model stream must fail")
\t\t\t\t\tlocal msg = tostring(err_w)
\t\t\t\t\tassert(
\t\t\t\t\t\t(msg:find("reload or model request already in progress", 1, true)
\t\t\t\t\t\t\tor msg:find("a model request is active", 1, true))
\t\t\t\t\t\t\tand msg:find("retry afterwards", 1, true),
\t\t\t\t\t\t"unexpected busy reload error: " .. msg
\t\t\t\t\t)
\t\t\t\t\tassert(
\t\t\t\t\t\tmare.config.plugins.terminals.enable_run_in_background == false,
\t\t\t\t\t\t"committed config must reflect false even when reload fails"
\t\t\t\t\t)
\t\t\t\t\t-- Running instance keeps prior true snapshot so schema and execution remain consistent.
\t\t\t\t\tlocal send_tool = assert(ctx.tools:get("terminal_send"))
\t\t\t\t\tassert(
\t\t\t\t\t\tsend_tool.parameters.properties.run_in_background ~= nil,
\t\t\t\t\t\t"prior active instance must keep run_in_background schema when reload failed"
\t\t\t\t\t)
\t\t\t\t\tlocal opened = ctx.tools:execute(
\t\t\t\t\t\t{ id = "busy-open", name = "terminal_open", arguments = { name = "busy-on" } },
\t\t\t\t\t\t{}
\t\t\t\t\t)
\t\t\t\t\tassert(not opened.is_error, opened.content)
\t\t\t\t\tlocal sent = ctx.tools:execute({
\t\t\t\t\t\tid = "busy-send",
\t\t\t\t\t\tname = "terminal_send",
\t\t\t\t\t\targuments = {
\t\t\t\t\t\t\tsession_id = opened.details.session_id,
\t\t\t\t\t\t\ttext = "echo still-bg",
\t\t\t\t\t\t\trun_in_background = true,
\t\t\t\t\t\t},
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not sent.is_error and sent.details.wait_reason == "background", tostring(sent.content))
\t\t\t\t\tlocal done_out = ctx.tools:execute({
\t\t\t\t\t\tid = "busy-wait",
\t\t\t\t\t\tname = "job_output",
\t\t\t\t\t\targuments = { job_id = sent.details.job_id, wait = true, timeout_ms = 2000 },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not done_out.is_error, done_out.content)
\t\t\t\t\tlocal closed = ctx.tools:execute({
\t\t\t\t\t\tid = "busy-close",
\t\t\t\t\t\tname = "terminal_close",
\t\t\t\t\t\targuments = { session_id = opened.details.session_id },
\t\t\t\t\t}, {})
\t\t\t\t\tassert(not closed.is_error and closed.details.stopped)
\t\t\t\t\tbusy_checked = true
\t\t\t\t\tlocal call_id = "busy-retry-1"
\t\t\t\t\tsink({ type = "tool_call_start", tool_call_id = call_id, name = "busy_retry_check" })
\t\t\t\t\treturn {
\t\t\t\t\t\trole = "assistant",
\t\t\t\t\t\tcontent = { { type = "tool_call", id = call_id, name = "busy_retry_check", arguments = {} } },
\t\t\t\t\t\tstop_reason = "tool_use",
\t\t\t\t\t}
\t\t\t\tend
\t\t\t\tassert(busy_checked and retry_checked, "busy reload and same-value retry must both complete")
\t\t\t\tlocal report = mare.env("TERMINAL_BUSY_RELOAD_REPORT")
\t\t\t\tif report then
\t\t\t\t\tmare.fs.write(report, mare.json.encode({ ok = true }))
\t\t\t\tend
\t\t\t\tsink({ type = "text_delta", delta = "busy reload recovery complete" })
\t\t\t\treturn {
\t\t\t\t\trole = "assistant",
\t\t\t\t\tcontent = { { type = "text", text = "busy reload recovery complete" } },
\t\t\t\t\tstop_reason = "stop",
\t\t\t\t}
\t\t\tend,
\t\t})
\tend,
}
"""


def run(args, env, cwd):
    p = subprocess.run(args, check=False, env=env, cwd=cwd, capture_output=True, text=True, timeout=90, encoding="utf-8")
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return p.stdout


with tempfile.TemporaryDirectory(prefix="mare-terminal-tui-matrix-") as tmp:
    base = Path(tmp)
    package = base / "package"
    (package / "plugins").mkdir(parents=True)
    shutil.copy(ROOT / "mare-plugin.toml", package)
    shutil.copytree(ROOT / "plugins/terminals", package / "plugins/terminals")
    (package / "plugins/terminal-tui-matrix").mkdir()
    (package / "plugins/terminal-tui-matrix/init.lua").write_text(FIXTURE_INIT, encoding="utf-8")
    (package / "plugins/terminal-bg-check").mkdir()
    (package / "plugins/terminal-bg-check/init.lua").write_text(BG_CHECK_INIT, encoding="utf-8")
    (package / "plugins/terminal-busy-reload").mkdir()
    (package / "plugins/terminal-busy-reload/init.lua").write_text(BUSY_RELOAD_INIT, encoding="utf-8")

    for args in (
        ["git", "init", "-q", "-b", "main"],
        ["git", "add", "plugins", "mare-plugin.toml"],
        [
            "git",
            "-c",
            "user.name=test",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-qm",
            "fixture",
        ],
    ):
        run(args, os.environ.copy(), package)

    # 1. Verify enable_run_in_background = false hides schema and rejects execution
    bg_home = base / "bg-home"
    (bg_home / "config").mkdir(parents=True)
    (bg_home / "config/init.lua").write_text(
        f'mare.setup {{model="faux/echo"}}\n'
        f'mare.plugins.add {{{{"test/terminal",url="{package.as_uri()}"}}}}\n'
        f'mare.plugin("terminals", {{enable_run_in_background=false}})\n',
        encoding="utf-8",
    )
    bg_env = os.environ.copy()
    bg_env["MARE_HOME"] = str(bg_home)
    work = base / "work"
    work.mkdir()
    run([BIN, "plugin", "sync"], bg_env, work)
    bg_report = base / "bg-report.json"
    bg_script = base / "bg-script.json"
    bg_script.write_text('[{"text":"bg check done"}]', encoding="utf-8")
    bg_env["TERMINAL_BG_REPORT"] = str(bg_report)
    bg_env["TERMINAL_EXPECT_HIDDEN"] = "1"
    bg_env["TERMINAL_TEST_RUNTIME_TOGGLE"] = "1"
    bg_env["MARE_FAUX_SCRIPT"] = str(bg_script)
    run([BIN, "--yolo", "-p", "--json", "--no-session", "check bg disabled"], bg_env, work)
    assert bg_report.exists() and json.loads(bg_report.read_text(encoding="utf-8"))["ok"], bg_report.read_text(encoding="utf-8")

    # 1b. Verify disabling built-in jobs service rejects run_in_background=true at execution time (schema follows config)
    nojobs_home = base / "nojobs-home"
    (nojobs_home / "config").mkdir(parents=True)
    (nojobs_home / "config/init.lua").write_text(
        f'mare.setup {{model="faux/echo"}}\n'
        f'mare.plugin("jobs", {{enabled=false}})\n'
        f'mare.plugins.add {{{{"test/terminal",url="{package.as_uri()}"}}}}\n',
        encoding="utf-8",
    )
    nojobs_env = os.environ.copy()
    nojobs_env["MARE_HOME"] = str(nojobs_home)
    run([BIN, "plugin", "sync"], nojobs_env, work)
    nojobs_report = base / "nojobs-report.json"
    nojobs_env["TERMINAL_BG_REPORT"] = str(nojobs_report)
    nojobs_env["MARE_FAUX_SCRIPT"] = str(bg_script)
    run([BIN, "--yolo", "-p", "--json", "--no-session", "check jobs disabled"], nojobs_env, work)
    assert nojobs_report.exists() and json.loads(nojobs_report.read_text(encoding="utf-8"))["ok"], nojobs_report.read_text(encoding="utf-8")

    # 1c. Verify busy reload fails while preserving prior active snapshot, then same-value retry recovers
    busy_home = base / "busy-home"
    (busy_home / "config").mkdir(parents=True)
    (busy_home / "config/init.lua").write_text(
        f'mare.setup {{model="terminal-busy/flow"}}\n'
        f'mare.plugins.add {{{{"test/terminal",url="{package.as_uri()}"}}}}\n',
        encoding="utf-8",
    )
    busy_env = os.environ.copy()
    busy_env["MARE_HOME"] = str(busy_home)
    run([BIN, "plugin", "sync"], busy_env, work)
    busy_report = base / "busy-report.json"
    busy_env["TERMINAL_BUSY_RELOAD_REPORT"] = str(busy_report)
    run([BIN, "--yolo", "-p", "--json", "--no-session", "check busy reload recovery"], busy_env, work)
    assert busy_report.exists() and json.loads(busy_report.read_text(encoding="utf-8"))["ok"], busy_report.read_text(encoding="utf-8")

    if os.name != "nt":
        import fcntl
        import pty
        import select
        import signal
        import struct
        import termios

        # 2. Real TUI resize matrix + CJK wide-char folding
        home = base / "home"
        (home / "config").mkdir(parents=True)
        (home / "config/init.lua").write_text(
            f'mare.setup {{model="terminal-matrix/flow"}}\n'
            f'mare.plugins.add {{{{"test/terminal",url="{package.as_uri()}"}}}}\n',
            encoding="utf-8",
        )
        env = os.environ.copy()
        env["MARE_HOME"] = str(home)
        run([BIN, "plugin", "sync"], env, work)

        report = base / "matrix-report.json"
        env.update(TERMINAL_MATRIX_REPORT=str(report), TERM="xterm-256color", MARE_NO_TERM_PROBE="1")
        pid, master = pty.fork()
        if pid == 0:
            os.chdir(work)
            os.execvpe(BIN, [BIN, "--yolo", "--set", "plugins.onboarding.plugins=false", "Exercise terminal TUI resize matrix"], env)

        sizes = [(40, 180), (24, 60), (35, 120), (30, 80)]
        size_idx = 0
        fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", *sizes[0], 0, 0))
        capture = bytearray()
        try:
            deadline = time.monotonic() + 45
            next_resize = time.monotonic() + 0.5
            while time.monotonic() < deadline and not report.exists():
                ready, _, _ = select.select([master], [], [], 0.1)
                if ready:
                    try:
                        capture.extend(os.read(master, 65536))
                    except OSError:
                        break
                if time.monotonic() >= next_resize and size_idx + 1 < len(sizes):
                    size_idx += 1
                    fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", *sizes[size_idx], 0, 0))
                    os.kill(pid, signal.SIGWINCH)
                    next_resize = time.monotonic() + 0.4

            # Give TUI a moment to render final state across a final resize
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 90, 0, 0))
            os.kill(pid, signal.SIGWINCH)
            settle = time.monotonic() + 0.5
            while time.monotonic() < settle:
                if select.select([master], [], [], 0.1)[0]:
                    try:
                        capture.extend(os.read(master, 65536))
                    except OSError:
                        break

            assert report.exists() and json.loads(report.read_text(encoding="utf-8"))["ok"], capture[-4000:]
            assert b"terminal_send" in capture, capture[-4000:]
            assert "中文宽字符".encode() in capture, capture[-4000:]
            assert b"more lines" in capture, capture[-4000:]

            next_exit_key = time.monotonic() + 0.3
            exit_deadline = time.monotonic() + 10
            while time.monotonic() < exit_deadline:
                if time.monotonic() >= next_exit_key:
                    os.write(master, b"\x04")
                    next_exit_key = time.monotonic() + 0.5
                ended, status = os.waitpid(pid, os.WNOHANG)
                if ended:
                    assert os.waitstatus_to_exitcode(status) == 0
                    pid = 0
                    break
                if select.select([master], [], [], 0.1)[0]:
                    try:
                        capture.extend(os.read(master, 65536))
                    except OSError:
                        pass
            assert pid == 0, "TUI did not exit after Ctrl+D"
        finally:
            if pid:
                os.killpg(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            os.close(master)

print("terminal TUI resize matrix, CJK folding, and enable_run_in_background=false E2E passed")
