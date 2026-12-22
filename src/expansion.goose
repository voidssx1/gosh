import executor;
import std;
import gosh_types;
import gosh_os;
import os;

// Simple pattern matching for shell globbing (* and ?)
fn glob_match(pattern: const u8[:], text: const u8[:]) -> bool {
    var p = 0;
    var t = 0;
    var star_p = -1;
    var star_t = -1;

    while t < text.len {
        if p < pattern.len && (pattern[p] == '?' || pattern[p] == text[t]) {
            p++;
            t++;
        } else if p < pattern.len && pattern[p] == '*' {
            star_p = p;
            star_t = t;
            p++;
        } else if star_p >= 0 {
            p = star_p + 1;
            star_t++;
            t = star_t;
        } else {
            return false;
        }
    }

    while p < pattern.len && pattern[p] == '*' {
        p++;
    }

    return p == pattern.len;
}

// Find variable in state or environment
fn get_var(state: const ShellState&, name: const u8[:], out: u8[..1024]&) -> bool {
    out.clear();

    // Check special variables first
    if name == "?" {
        format(out, state.last_status);
        return true;
    }
    if name == "$" {
        format(out, state.pid);
        return true;
    }
    if name == "!" {
        format(out, state.last_bg_pid);
        return true;
    }
    if name == "#" {
        format(out, state.script_args.len);
        return true;
    }
    if name == "0" {
        if state.script_name.len > 0 {
            format(out, state.script_name);
        } else {
            format(out, "gosh");
        }
        return true;
    }
    if name.len > 0 && ascii::is_digit(name[0]) {
        let arg_num, is_num = parse_int(name);
        if is_num && arg_num >= 1 && arg_num <= state.script_args.len {
            format(out, state.script_args[(arg_num - 1) as i64]);
            return true;
        }
    }
    if name == "PWD" {
        format(out, state.cwd);
        return true;
    }
    if name == "HOME" {
        format(out, state.home);
        return true;
    }
    if name == "USER" {
        format(out, state.user);
        return true;
    }

    // Check shell state variables (most recent first)
    for i in state.var_count {
        let idx = state.var_count - 1 - i;
        if state.vars[idx].name == name {
            format(out, state.vars[idx].val);
            return true;
        }
    }

    // Fallback to OS environment
    var env_buf: u8[>..] = [];
    if env(name, env_buf) {
        format(out, env_buf);
        return true;
    }

    return false;
}

// Set or update a variable in state
fn set_var(state: ShellState&, name: const u8[:], val: const u8[:], export_to_env: bool) -> i32 {
    // Preserve export status when assigning an existing shell variable.
    for i in state.var_count {
        if state.vars[i].name == name {
            let exported = state.vars[i].exported || export_to_env;
            if exported && gosh_setenv(name, val) != 0 {
                print("gosh: failed to update environment variable: ", name);
                return 1;
            }
            state.vars[i].val.clear();
            format(state.vars[i].val, val);
            state.vars[i].exported = exported;
            return 0;
        }
    }

    // Inherited environment variables may not yet have a shell-state entry.
    var env_buf: u8[>..] = [];
    let exported = export_to_env || env(name, env_buf);
    if state.var_count < 256 {
        if exported && gosh_setenv(name, val) != 0 {
            print("gosh: failed to update environment variable: ", name);
            return 1;
        }
        var v = ShellVar { exported: exported };
        format(v.name, name);
        format(v.val, val);
        state.vars.push(v);
        state.var_count = state.vars.len as i32;
    }
    return 0;
}

fn get_var_int(state: const ShellState&, name: const u8[:], val: i64&) -> bool {
    if name.len == 0 { return false; }
    for i in state.var_count {
        let idx = state.var_count - 1 - i;
        if state.vars[idx].name == name {
            let v, vok = parse_int(state.vars[idx].val);
            if vok {
                val = v;
                return true;
            }
            return false;
        }
    }
    var buf: u8[..1024] = [];
    if get_var(state, name, buf) {
        let v, vok = parse_int(buf);
        if vok {
            val = v;
            return true;
        }
    }
    return false;
}

// Arithmetic follows the POSIX precedence ladder, from loose to tight:
//   ?: | || | && | | | ^ | & | == != | < <= > >= | << >> | + - | * / %
// with unary + - ! ~ binding tighter than any binary operator. Values are
// 64-bit two's-complement integers and every operation wraps modulo 2^64.
// Division truncates toward zero, the remainder takes the dividend's sign,
// and evaluating / or % with a zero divisor is an error that yields 0.
// Shift counts are masked to the low six bits.

let ARITH_I64_MIN: i64 = -9223372036854775807 - 1;

fn arith_skip_ws(s: const u8[:], pos: i64&) {
    while pos < s.len && (s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\n' || s[pos] == '\r') {
        pos++;
    }
}

fn arith_starts_with(s: const u8[:], pos: i64, lit: const u8[:]) -> bool {
    if pos < 0 || pos + lit.len > s.len { return false; }
    for k in lit.len {
        if s[pos + k] != lit[k] { return false; }
    }
    return true;
}

// Operator ids, matched longest first so '<<' never becomes two '<'.
let ARITH_OP_OR = 1;
let ARITH_OP_AND = 2;
let ARITH_OP_BOR = 3;
let ARITH_OP_BXOR = 4;
let ARITH_OP_BAND = 5;
let ARITH_OP_EQ = 6;
let ARITH_OP_NE = 7;
let ARITH_OP_LE = 8;
let ARITH_OP_GE = 9;
let ARITH_OP_LT = 10;
let ARITH_OP_GT = 11;
let ARITH_OP_SHL = 12;
let ARITH_OP_SHR = 13;
let ARITH_OP_ADD = 14;
let ARITH_OP_SUB = 15;
let ARITH_OP_MUL = 16;
let ARITH_OP_DIV = 17;
let ARITH_OP_MOD = 18;

fn arith_op_at(s: const u8[:], pos: i64, oplen: i64&) -> i32 {
    if arith_starts_with(s, pos, "||") { oplen = 2;
    return ARITH_OP_OR; }
    if arith_starts_with(s, pos, "&&") { oplen = 2;
    return ARITH_OP_AND; }
    if arith_starts_with(s, pos, "==") { oplen = 2;
    return ARITH_OP_EQ; }
    if arith_starts_with(s, pos, "!=") { oplen = 2;
    return ARITH_OP_NE; }
    if arith_starts_with(s, pos, "<=") { oplen = 2;
    return ARITH_OP_LE; }
    if arith_starts_with(s, pos, ">=") { oplen = 2;
    return ARITH_OP_GE; }
    if arith_starts_with(s, pos, "<<") { oplen = 2;
    return ARITH_OP_SHL; }
    if arith_starts_with(s, pos, ">>") { oplen = 2;
    return ARITH_OP_SHR; }
    if arith_starts_with(s, pos, "|") { oplen = 1;
    return ARITH_OP_BOR; }
    if arith_starts_with(s, pos, "^") { oplen = 1;
    return ARITH_OP_BXOR; }
    if arith_starts_with(s, pos, "&") { oplen = 1;
    return ARITH_OP_BAND; }
    if arith_starts_with(s, pos, "<") { oplen = 1;
    return ARITH_OP_LT; }
    if arith_starts_with(s, pos, ">") { oplen = 1;
    return ARITH_OP_GT; }
    if arith_starts_with(s, pos, "+") { oplen = 1;
    return ARITH_OP_ADD; }
    if arith_starts_with(s, pos, "-") { oplen = 1;
    return ARITH_OP_SUB; }
    if arith_starts_with(s, pos, "*") { oplen = 1;
    return ARITH_OP_MUL; }
    if arith_starts_with(s, pos, "/") { oplen = 1;
    return ARITH_OP_DIV; }
    if arith_starts_with(s, pos, "%") { oplen = 1;
    return ARITH_OP_MOD; }
    oplen = 0;
    return 0;
}

fn arith_prec(id: i32) -> i32 {
    if id == ARITH_OP_OR { return 1; }
    if id == ARITH_OP_AND { return 2; }
    if id == ARITH_OP_BOR { return 3; }
    if id == ARITH_OP_BXOR { return 4; }
    if id == ARITH_OP_BAND { return 5; }
    if id == ARITH_OP_EQ || id == ARITH_OP_NE { return 6; }
    if id == ARITH_OP_LE || id == ARITH_OP_GE || id == ARITH_OP_LT || id == ARITH_OP_GT { return 7; }
    if id == ARITH_OP_SHL || id == ARITH_OP_SHR { return 8; }
    if id == ARITH_OP_ADD || id == ARITH_OP_SUB { return 9; }
    if id == ARITH_OP_MUL || id == ARITH_OP_DIV || id == ARITH_OP_MOD { return 10; }
    return 0;
}

fn arith_wrap_add(a: i64, b: i64) -> i64 { return (a as u64 + b as u64) as i64; }
fn arith_wrap_sub(a: i64, b: i64) -> i64 { return (a as u64 - b as u64) as i64; }
fn arith_wrap_mul(a: i64, b: i64) -> i64 { return (a as u64 * b as u64) as i64; }
fn arith_wrap_neg(a: i64) -> i64 { return (0 - a as u64) as i64; }
fn arith_wrap_not(a: i64) -> i64 { return (a as u64 ^ 0xffffffffffffffff) as i64; }

fn arith_apply(id: i32, a: i64, b: i64, err: i32&) -> i64 {
    if id == ARITH_OP_ADD { return arith_wrap_add(a, b); }
    if id == ARITH_OP_SUB { return arith_wrap_sub(a, b); }
    if id == ARITH_OP_MUL { return arith_wrap_mul(a, b); }
    if id == ARITH_OP_DIV {
        if b == 0 { err = 1; return 0; }
        // Wrapping the single overflowing quotient keeps the result defined.
        if a == ARITH_I64_MIN && b == -1 { return ARITH_I64_MIN; }
        return a / b;
    }
    if id == ARITH_OP_MOD {
        if b == 0 { err = 1; return 0; }
        if b == -1 { return 0; }
        // Derive the remainder from truncating division: Goose's `%` is not a
        // truncating remainder for negative operands.
        let q = a / b;
        return arith_wrap_sub(a, arith_wrap_mul(q, b));
    }
    if id == ARITH_OP_SHL {
        return ((a as u64) << ((b & 63) as u32)) as i64;
    }
    if id == ARITH_OP_SHR {
        return a >> ((b & 63) as u32);
    }
    if id == ARITH_OP_BAND { return a & b; }
    if id == ARITH_OP_BOR { return a | b; }
    if id == ARITH_OP_BXOR { return a ^ b; }
    if id == ARITH_OP_EQ { return if a == b { 1 } else { 0 }; }
    if id == ARITH_OP_NE { return if a != b { 1 } else { 0 }; }
    if id == ARITH_OP_LT { return if a < b { 1 } else { 0 }; }
    if id == ARITH_OP_LE { return if a <= b { 1 } else { 0 }; }
    if id == ARITH_OP_GT { return if a > b { 1 } else { 0 }; }
    if id == ARITH_OP_GE { return if a >= b { 1 } else { 0 }; }
    if id == ARITH_OP_OR { return if a != 0 || b != 0 { 1 } else { 0 }; }
    if id == ARITH_OP_AND { return if a != 0 && b != 0 { 1 } else { 0 }; }
    return 0;
}

recursive fn arith_binary(state: const ShellState&, s: const u8[:], pos: i64&, min_prec: i32, err: i32&) -> i64 {
    var left = arith_unary(state, s, pos, err);
    loop {
        arith_skip_ws(s, pos);
        var oplen: i64 = 0;
        let id = arith_op_at(s, pos, oplen);
        if id == 0 { break; }
        let prec = arith_prec(id);
        if prec < min_prec { break; }
        pos += oplen;
        let right = arith_binary(state, s, pos, prec + 1, err);
        left = arith_apply(id, left, right, err);
    }
    return left;
}

recursive fn arith_unary(state: const ShellState&, s: const u8[:], pos: i64&, err: i32&) -> i64 {
    arith_skip_ws(s, pos);
    if pos < s.len {
        let c = s[pos];
        if c == '+' { pos++; return arith_unary(state, s, pos, err); }
        if c == '-' { pos++; return arith_wrap_neg(arith_unary(state, s, pos, err)); }
        if c == '~' { pos++; return arith_wrap_not(arith_unary(state, s, pos, err)); }
        if c == '!' {
            pos++;
            let v = arith_unary(state, s, pos, err);
            return if v == 0 { 1 } else { 0 };
        }
    }
    return arith_primary(state, s, pos, err);
}

recursive fn arith_primary(state: const ShellState&, s: const u8[:], pos: i64&, err: i32&) -> i64 {
    arith_skip_ws(s, pos);
    if pos >= s.len { err = 1; return 0; }

    if s[pos] == '(' {
        pos++;
        let v = arith_expr(state, s, pos, err);
        arith_skip_ws(s, pos);
        if pos < s.len && s[pos] == ')' { pos++; } else { err = 1; }
        return v;
    }

    if ascii::is_digit(s[pos]) {
        // Decimal, or hexadecimal when prefixed with 0x/0X. Accumulate in u64 so
        // a literal beyond the signed range wraps instead of overflowing.
        var acc: u64 = 0;
        if s[pos] == '0' && pos + 1 < s.len && (s[pos + 1] == 'x' || s[pos + 1] == 'X') {
            pos += 2;
            var digits = 0;
            while pos < s.len && ascii::hex_value(s[pos]) >= 0 {
                let d = ascii::hex_value(s[pos]);
                acc = acc * 16 + d as u64;
                pos++;
                digits++;
            }
            if digits == 0 { err = 1; return 0; }
        } else {
            while pos < s.len && ascii::is_digit(s[pos]) {
                acc = acc * 10 + (s[pos] - '0');
                pos++;
            }
        }
        return acc as i64;
    }

    if ascii::is_alpha(s[pos]) || s[pos] == '_' {
        let start = pos;
        while pos < s.len && (ascii::is_alnum(s[pos]) || s[pos] == '_') { pos++; }
        var v: i64 = 0;
        if get_var_int(state, s[start..pos], v) { return v; }
        // Unset variables evaluate to 0, matching shell arithmetic.
        return 0;
    }

    err = 1;
    return 0;
}

recursive fn arith_expr(state: const ShellState&, s: const u8[:], pos: i64&, err: i32&) -> i64 {
    let cond = arith_binary(state, s, pos, 1, err);
    arith_skip_ws(s, pos);
    if pos < s.len && s[pos] == '?' {
        pos++;
        // Parse both arms to advance the cursor, but only the selected arm's
        // errors count so the unused arm cannot fail the expansion.
        var then_err: i32 = 0;
        let then_val = arith_expr(state, s, pos, then_err);
        arith_skip_ws(s, pos);
        var else_err: i32 = 0;
        var else_val: i64 = 0;
        if pos < s.len && s[pos] == ':' {
            pos++;
            else_val = arith_expr(state, s, pos, else_err);
        } else {
            else_err = 1;
        }
        if cond != 0 {
            if then_err != 0 { err = then_err; }
            return then_val;
        }
        if else_err != 0 { err = else_err; }
        return else_val;
    }
    return cond;
}

fn eval_arith(state: const ShellState&, expr: const u8[:]) -> i64 {
    var s = trim(expr);
    if s.len == 0 { return 0; }
    var pos: i64 = 0;
    var err: i32 = 0;
    let v = arith_expr(state, s, pos, err);
    arith_skip_ws(s, pos);
    if err != 0 || pos != s.len { return 0; }
    return v;
}

// Find the closing pair after all arithmetic grouping parentheses are closed.
fn arithmetic_end(word: const u8[:], start: i64) -> i64 {
    var depth = 0;
    var j = start;
    while j < word.len {
        if word[j] == '(' { depth++; }
        else if word[j] == ')' {
            if depth == 0 {
                if j + 1 < word.len && word[j + 1] == ')' { return j; }
                return -1;
            }
            depth--;
        }
        j++;
    }
    return -1;
}

// Capture subshell output for $(...) and `...`
fn capture_subshell_output(state: const ShellState&, sub_cmd: const u8[:], out: u8[..128]&) {
    var p: i32[2] = [-1, -1];
    if gosh_pipe(p[0]) != 0 { return; }

    let pid = gosh_fork();
    if pid < 0 {
        gosh_close(p[0]);
        gosh_close(p[1]);
        return;
    }

    if pid == 0 {
        gosh_reset_signals();
        gosh_close(p[0]);
        gosh_dup2(p[1], 1);
        gosh_close(p[1]);

        var sub_state = state;
        execute_script(sub_state, sub_cmd);
        gosh_exit(sub_state.last_status);
    }

    gosh_close(p[1]);

    var cap_buf: u8[4096] = [0; 4096];
    let n = gosh_read_fd(p[0], cap_buf);
    gosh_close(p[0]);
    gosh_wait_pid(pid);

    if n > 0 {
        var end = n;
        while end > 0 && (cap_buf[end - 1] == '\n' || cap_buf[end - 1] == '\r') {
            end--;
        }
        format(out, cap_buf[..end]);
    }
}

// Expand a single word: variables, arithmetic $((...)), cmd sub $(...), tilde
fn expand_word(state: const ShellState&, word: const u8[:], out: u8[..128]&) {
    out.clear();
    if word.len == 0 { return; }

    var has_special = false;
    for b in word {
        if b == '$' || b == '~' || b == '"' || b == '\'' || b == '\\' || b == '`' {
            has_special = true;
            break;
        }
    }
    if !has_special {
        format(out, word);
        return;
    }

    var i = 0;
    let len = word.len;

    // Tilde expansion at start of word
    if word[0] == '~' && (len == 1 || word[1] == '/') {
        format(out, state.home);
        i = 1;
    }

    while i < len {
        let c = word[i];

        // 1. Single quotes: verbatim content, absolutely no expansions
        if c == '\'' {
            i++;
            while i < len && word[i] != '\'' {
                out.push(word[i]);
                i++;
            }
            if i < len && word[i] == '\'' {
                i++;
            }
            continue;
        }

        // 2. Double quotes: variable and subshell expansions, no globbing
        if c == '"' {
            i++;
            while i < len && word[i] != '"' {
                let qc = word[i];
                if qc == '\\' && i + 1 < len {
                    let next = word[i + 1];
                    if next == '"' || next == '\\' || next == '$' || next == '`' {
                        out.push(next);
                        i += 2;
                        continue;
                    }
                }

                // Arithmetic must be recognized before the $(...) prefix.
                if qc == '$' && i + 2 < len && word[i + 1] == '(' && word[i + 2] == '(' {
                    let start = i + 3;
                    let end = arithmetic_end(word, start);
                    if end >= 0 {
                        format(out, eval_arith(state, word[start..end]));
                        i = end + 2;
                        continue;
                    }
                }

                // Command substitution inside double quotes
                if qc == '$' && i + 1 < len && word[i + 1] == '(' {
                    let start = i + 2;
                    var depth = 1;
                    var end = -1;
                    var j = start;
                    while j < len {
                        if word[j] == '(' { depth++; }
                        else if word[j] == ')' {
                            depth--;
                            if depth == 0 { end = j; break; }
                        }
                        j++;
                    }
                    if end >= 0 {
                        var cap: u8[..128] = [];
                        capture_subshell_output(state, word[start..end], cap);
                        format(out, cap);
                        i = end + 1;
                        continue;
                    }
                }

                // Variable inside double quotes: ${VAR} or $VAR
                if qc == '$' && i + 1 < len {
                    if word[i + 1] == '{' {
                        let start = i + 2;
                        var end = -1;
                        var j = start;
                        while j < len {
                            if word[j] == '}' { end = j; break; }
                            j++;
                        }
                        if end >= 0 {
                            let full_param = word[start..end];
                            let dash_idx = find(full_param, ":-");
                            if dash_idx >= 0 {
                                let var_name = full_param[..dash_idx];
                                let def_val = full_param[dash_idx + 2..];
                                var val_buf: u8[..1024] = [];
                                if get_var(state, var_name, val_buf) && val_buf.len > 0 {
                                    format(out, val_buf);
                                } else if def_val.len > 0 {
                                    format(out, def_val);
                                }
                            } else if full_param.len > 1 && full_param[0] == '#' {
                                var val_buf: u8[..1024] = [];
                                if get_var(state, full_param[1..], val_buf) {
                                    format(out, val_buf.len);
                                } else {
                                    format(out, 0);
                                }
                            } else {
                                var val_buf: u8[..1024] = [];
                                if get_var(state, full_param, val_buf) {
                                    format(out, val_buf);
                                }
                            }
                            i = end + 1;
                            continue;
                        }
                    } else if word[i + 1] == '?' || word[i + 1] == '$' || word[i + 1] == '!' || word[i + 1] == '#' || ascii::is_digit(word[i + 1]) {
                        var special_name: u8[..4] = [];
                        special_name.push(word[i + 1]);
                        var val_buf: u8[..1024] = [];
                        if get_var(state, special_name, val_buf) {
                            format(out, val_buf);
                        }
                        i += 2;
                        continue;
                    } else if ascii::is_alpha(word[i + 1]) || word[i + 1] == '_' {
                        let start = i + 1;
                        var j = start;
                        while j < len && (ascii::is_alnum(word[j]) || word[j] == '_') {
                            j++;
                        }
                        let var_name = word[start..j];
                        var val_buf: u8[..1024] = [];
                        if get_var(state, var_name, val_buf) {
                            format(out, val_buf);
                        }
                        i = j;
                        continue;
                    }
                }

                out.push(qc);
                i++;
            }
            if i < len && word[i] == '"' {
                i++;
            }
            continue;
        }

        // 3. Unquoted expansions: Arithmetic $((...))
        if c == '$' && i + 2 < len && word[i + 1] == '(' && word[i + 2] == '(' {
            let start = i + 3;
            let end = arithmetic_end(word, start);
            if end >= 0 {
                let res = eval_arith(state, word[start..end]);
                format(out, res);
                i = end + 2;
                continue;
            }
        }

        // 4. Unquoted Command substitution $(...)
        if c == '$' && i + 1 < len && word[i + 1] == '(' {
            let start = i + 2;
            var depth = 1;
            var end = -1;
            var j = start;
            while j < len {
                if word[j] == '(' { depth++; }
                else if word[j] == ')' {
                    depth--;
                    if depth == 0 {
                        end = j;
                        break;
                    }
                }
                j++;
            }
            if end >= 0 {
                let sub_cmd = word[start..end];
                var cap: u8[..128] = [];
                capture_subshell_output(state, sub_cmd, cap);
                format(out, cap);
                i = end + 1;
                continue;
            }
        }

        // 5. Unquoted Command substitution `...`
        if c == '`' {
            let start = i + 1;
            var end = -1;
            var j = start;
            while j < len {
                if word[j] == '`' {
                    end = j;
                    break;
                }
                j++;
            }
            if end >= 0 {
                let sub_cmd = word[start..end];
                var cap: u8[..128] = [];
                capture_subshell_output(state, sub_cmd, cap);
                format(out, cap);
                i = end + 1;
                continue;
            }
        }

        // 6. Unquoted Variable expansion: ${VAR} or ${VAR:-default} or $VAR
        if c == '$' && i + 1 < len {
            if word[i + 1] == '{' {
                let start = i + 2;
                var end = -1;
                var j = start;
                while j < len {
                    if word[j] == '}' {
                        end = j;
                        break;
                    }
                    j++;
                }
                if end >= 0 {
                    let full_param = word[start..end];
                    let dash_idx = find(full_param, ":-");

                    if dash_idx >= 0 {
                        let var_name = full_param[..dash_idx];
                        let def_val = full_param[dash_idx + 2..];
                        var val_buf: u8[..1024] = [];
                        if get_var(state, var_name, val_buf) && val_buf.len > 0 {
                            format(out, val_buf);
                        } else if def_val.len > 0 {
                            format(out, def_val);
                        }
                    } else if full_param.len > 1 && full_param[0] == '#' {
                        var val_buf: u8[..1024] = [];
                        if get_var(state, full_param[1..], val_buf) {
                            format(out, val_buf.len);
                        } else {
                            format(out, 0);
                        }
                    } else {
                        var val_buf: u8[..1024] = [];
                        if get_var(state, full_param, val_buf) {
                            format(out, val_buf);
                        }
                    }

                    i = end + 1;
                    continue;
                }
            } else if word[i + 1] == '?' || word[i + 1] == '$' || word[i + 1] == '!' || word[i + 1] == '#' || ascii::is_digit(word[i + 1]) {
                var special_name: u8[..4] = [];
                special_name.push(word[i + 1]);
                var val_buf: u8[..1024] = [];
                if get_var(state, special_name, val_buf) {
                    format(out, val_buf);
                }
                i += 2;
                continue;
            } else if ascii::is_alpha(word[i + 1]) || word[i + 1] == '_' {
                let start = i + 1;
                var j = start;
                while j < len && (ascii::is_alnum(word[j]) || word[j] == '_') {
                    j++;
                }
                let var_name = word[start..j];
                var val_buf: u8[..1024] = [];
                if get_var(state, var_name, val_buf) {
                    format(out, val_buf);
                }
                i = j;
                continue;
            }
        }

        out.push(c);
        i++;
    }
}

// Return the exclusive end of a `$` construct starting at i, or i when the
// byte does not begin a supported expansion.
fn heredoc_dollar_end(body: const u8[:], i: i64) -> i64 {
    if i + 1 >= body.len { return i; }
    let next = body[i + 1];
    if next == '{' {
        var j = i + 2;
        while j < body.len {
            if body[j] == '}' { return j + 1; }
            j++;
        }
        return i;
    }
    if next == '(' {
        if i + 2 < body.len && body[i + 2] == '(' {
            let end = arithmetic_end(body, i + 3);
            if end >= 0 { return end + 2; }
            return i;
        }
        var depth = 1;
        var j = i + 2;
        while j < body.len {
            if body[j] == '(' { depth++; }
            else if body[j] == ')' {
                depth--;
                if depth == 0 { return j + 1; }
            }
            j++;
        }
        return i;
    }
    if next == '?' || next == '$' || next == '!' || next == '#' || ascii::is_digit(next) { return i + 2; }
    if ascii::is_alpha(next) || next == '_' {
        var j = i + 2;
        while j < body.len && (ascii::is_alnum(body[j]) || body[j] == '_') { j++; }
        return j;
    }
    return i;
}

// Expand a here-document body. Quotes are literal here, so unlike expand_word
// only `$` and backticks expand, and a backslash escapes just '$', '`', '\\',
// and newline. The result may span multiple lines and is bounded by `out`.
fn expand_heredoc_body(state: const ShellState&, body: const u8[:], out: u8[..512]&) -> bool {
    var i = 0;
    while i < body.len {
        let c = body[i];

        if c == '\\' && i + 1 < body.len {
            let next = body[i + 1];
            if next == '$' || next == '`' || next == '\\' {
                if out.len + 1 > 512 { return false; }
                out.push(next);
                i += 2;
                continue;
            }
            if next == '\n' {
                i += 2;
                continue;
            }
            if out.len + 1 > 512 { return false; }
            out.push(c);
            i++;
            continue;
        }

        var end: i64 = i;
        if c == '$' {
            end = heredoc_dollar_end(body, i);
        } else if c == '`' {
            var j = i + 1;
            while j < body.len {
                if body[j] == '`' { end = j + 1; break; }
                j++;
            }
        }
        if end > i {
            if end - i > 128 {
                if out.len + 1 > 512 { return false; }
                out.push(c);
                i++;
                continue;
            }
            var piece: u8[..128] = [];
            format(piece, body[i..end]);
            var exp: u8[..128] = [];
            expand_word(state, piece, exp);
            if out.len + exp.len > 512 { return false; }
            format(out, exp);
            i = end;
            continue;
        }

        if out.len + 1 > 512 { return false; }
        out.push(c);
        i++;
    }
    return true;
}

// Bytewise ordering (LC_ALL=C), independent of the process locale.
fn glob_less(a: const u8[:], b: const u8[:]) -> bool {
    var i = 0;
    while i < a.len && i < b.len {
        if a[i] != b[i] { return a[i] < b[i]; }
        i++;
    }
    return a.len < b.len;
}

// Walk one path component at a time. Literal prefixes retain their spelling.
// false means a fixed expansion buffer could not represent the complete result.
recursive fn glob_paths(pattern: const u8[:], prefix: const u8[:], matches: u8[..128][..16]&) -> bool {
    if pattern.len == 0 {
        if gosh_file_exists(prefix) != 0 {
            if matches.len >= 16 { return false; }
            var word: u8[..128] = [];
            format(word, prefix);
            matches.push(word);
        }
        return true;
    }
    var end = 0;
    while end < pattern.len && pattern[end] != '/' { end++; }
    let component = pattern[..end];
    let has_slash = end < pattern.len;
    let rest = if has_slash { pattern[end + 1..] } else { pattern[end..] };
    let wild = find(component, "*") >= 0 || find(component, "?") >= 0;
    if !wild {
        if prefix.len + component.len + (if has_slash { 1 } else { 0 }) > 128 { return false; }
        var path: u8[..128] = [];
        format(path, prefix, component);
        if has_slash { path.push('/'); }
        return glob_paths(rest, path, matches);
    }

    var entries: u8[8192] = [0; 8192];
    let n = gosh_glob_list_dir(prefix, entries);
    if n == -2 { return false; }
    if n < 0 { return true; }
    var complete = true;
    each_split(entries[..n], '\0') {
        if it.len > 0 && (it[0] != '.' || component[0] == '.') && glob_match(component, it) {
            if prefix.len + it.len + (if has_slash { 1 } else { 0 }) > 128 {
                complete = false;
            } else if complete {
                var path: u8[..128] = [];
                format(path, prefix, it);
                if has_slash { path.push('/'); }
                if !has_slash {
                    if matches.len >= 16 { complete = false; }
                    else { matches.push(path); }
                } else if !glob_paths(rest, path, matches) { complete = false; }
            }
        }
    };
    return complete;
}

// Expand a word list with globbing and variable expansion.
fn expand_arguments(state: const ShellState&, raw_args: const u8[..128][..16]&, expanded_args: u8[..128][..16]&) -> bool {
    expanded_args.clear();
    for arg in raw_args {
        var exp: u8[..128] = [];
        expand_word(state, arg, exp);
        let is_quoted = starts_with(arg, "\"") || starts_with(arg, "'");
        if !is_quoted && (find(exp, "*") >= 0 || find(exp, "?") >= 0) {
            var matches: u8[..128][..16] = [];
            if !glob_paths(exp, "", matches) { return false; }
            // Insertion sort over the bounded result set.
            for i in matches.len {
                var j = i;
                while j > 0 && glob_less(matches[j], matches[j - 1]) {
                    let tmp = matches[j];
                    matches[j] = matches[j - 1];
                    matches[j - 1] = tmp;
                    j--;
                }
            }
            if matches.len == 0 { matches.push(exp); }
            if expanded_args.len + matches.len > 16 { return false; }
            for word in matches { expanded_args.push(word); }
        } else {
            if expanded_args.len >= 16 { return false; }
            expanded_args.push(exp);
        }
    }
    return true;
}
