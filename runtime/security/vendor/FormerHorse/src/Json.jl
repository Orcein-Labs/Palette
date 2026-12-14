"""
    Json

Hand-written JSON parser and writer for FormerHorse. Stdlib only — no JSON.jl.

Fail-closed policies (all deliberate, all loud):

- **Number policy.** Integer literals (no `.`, no `e`/`E`) parse to `Int64`
  when they fit, otherwise to `BigInt` — exact, never silently `Float64`.
  Literals with `.` or `e`/`E` parse to `Float64`; a literal that overflows
  the finite `Float64` range (e.g. `1e999`) is a parse error, not `Inf`,
  while one that underflows (e.g. `1e-999`) rounds to signed zero, the
  correct IEEE rounding. Leading zeros, bare `+`, `NaN`/`Infinity` literals
  are rejected.
- **Duplicate object keys are rejected**, with the offending key named.
- **Depth is capped** (`max_depth`, default 100, hard ceiling 1000): nesting
  beyond the cap is a clean `JsonParseError`, never a stack overflow.
- **Strings** implement the full escape set including surrogate pairs; lone
  surrogates, unescaped control characters (< 0x20), and invalid UTF-8 are
  parse errors. A UTF-8 BOM is rejected (strip it explicitly if present).
- **Trailing garbage** after the top-level value is a parse error.
- **`stringify`** sorts object keys (deterministic output), writes `Float64`
  in shortest round-trip form, and throws on `NaN`/`Inf` (JSON has no such
  values) and on any unsupported type.

Parsed values use the model
`Union{Dict{String,Any}, Vector{Any}, String, Int64, BigInt, Float64, Bool, Nothing}`.

Note: `using FormerHorse.Json` brings `parse` into scope, shadowing
`Base.parse` in that scope. Qualify as `Json.parse` if that bites.
"""
module Json

export JsonParseError, JsonValue, parse, stringify, parse_file, write_file,
       get_str, get_int, get_bigint, get_float, get_bool, get_obj, get_arr,
       opt_str, opt_int, opt_float, opt_bool, opt_obj, opt_arr

"""The value model produced by [`parse`](@ref) and accepted by [`stringify`](@ref)."""
const JsonValue = Union{Dict{String,Any}, Vector{Any}, String,
                        Int64, BigInt, Float64, Bool, Nothing}

# Hard ceiling on nesting depth: keeps parser/writer recursion stack-safe
# regardless of the caller-supplied max_depth.
const MAX_DEPTH_LIMIT = 1000

# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------

"""
    JsonParseError <: Exception

A JSON parse failure. Fields: `msg` (what went wrong), `pos` (1-based byte
position in the input where the error was detected; `ncodeunits + 1` at end
of input), `line`/`col` (1-based, `col` counted in characters), `context`
(the sanitized source line around the error, windowed if very long), and
`caret` (1-based character column of the caret within `context`).
"""
struct JsonParseError <: Exception
    msg::String
    pos::Int
    line::Int
    col::Int
    context::String
    caret::Int
end

function Base.showerror(io::IO, e::JsonParseError)
    print(io, "JsonParseError at byte ", e.pos,
          " (line ", e.line, ", column ", e.col, "): ", e.msg)
    if !isempty(e.context)
        print(io, "\n    ", e.context, "\n    ", " "^(e.caret - 1), "^")
    end
    return nothing
end

# ---------------------------------------------------------------------------
# UTF-8 validation (byte-level; gives exact error positions)
# ---------------------------------------------------------------------------

@inline _is_cont(c::UInt8) = 0x80 <= c <= 0xBF

"""
Length in bytes of the valid UTF-8 sequence starting at `b[i]`, or 0 if the
bytes at `i` do not start a valid sequence (rejects overlong forms,
UTF-8-encoded surrogates, and code points above U+10FFFF).
"""
function _utf8_len(b::Vector{UInt8}, i::Int)::Int
    n = length(b)
    x = b[i]
    x < 0x80 && return 1
    if 0xC2 <= x <= 0xDF
        return (i + 1 <= n && _is_cont(b[i + 1])) ? 2 : 0
    elseif x == 0xE0
        return (i + 2 <= n && 0xA0 <= b[i + 1] <= 0xBF && _is_cont(b[i + 2])) ? 3 : 0
    elseif (0xE1 <= x <= 0xEC) || x == 0xEE || x == 0xEF
        return (i + 2 <= n && _is_cont(b[i + 1]) && _is_cont(b[i + 2])) ? 3 : 0
    elseif x == 0xED
        return (i + 2 <= n && 0x80 <= b[i + 1] <= 0x9F && _is_cont(b[i + 2])) ? 3 : 0
    elseif x == 0xF0
        return (i + 3 <= n && 0x90 <= b[i + 1] <= 0xBF &&
                _is_cont(b[i + 2]) && _is_cont(b[i + 3])) ? 4 : 0
    elseif 0xF1 <= x <= 0xF3
        return (i + 3 <= n && _is_cont(b[i + 1]) && _is_cont(b[i + 2]) &&
                _is_cont(b[i + 3])) ? 4 : 0
    elseif x == 0xF4
        return (i + 3 <= n && 0x80 <= b[i + 1] <= 0x8F &&
                _is_cont(b[i + 2]) && _is_cont(b[i + 3])) ? 4 : 0
    end
    return 0
end

function _make_error(b::Vector{UInt8}, pos::Int, msg::String)::JsonParseError
    n = length(b)
    p = clamp(pos, 1, n + 1)
    # Locate the line containing byte p.
    line = 1
    line_start = 1
    i = 1
    while i < p && i <= n
        if b[i] == 0x0A
            line += 1
            line_start = i + 1
        end
        i += 1
    end
    line_end = n + 1
    j = line_start
    while j <= n
        if b[j] == 0x0A
            line_end = j
            break
        end
        j += 1
    end
    # Sanitize the line into per-character strings (invalid bytes become
    # U+FFFD, tabs become one space so the caret lines up), tracking the
    # character column of byte p.
    chars = String[]
    col = 1
    i = line_start
    while i < line_end
        len = _utf8_len(b, i)
        if len == 0
            push!(chars, "\uFFFD")
            i + 1 <= p && (col += 1)
            i += 1
        else
            s = String(b[i:i + len - 1])
            push!(chars, s == "\t" ? " " : s)
            i + len <= p && (col += 1)
            i += len
        end
    end
    if !isempty(chars) && chars[end] == "\r"
        pop!(chars)  # CRLF: don't show the CR
    end
    # Window very long lines around the caret.
    nch = length(chars)
    if nch <= 80
        context = join(chars)
        caret = col
    else
        start = clamp(col - 40, 1, nch - 79)
        stop = start + 79
        context = (start > 1 ? "\u2026" : "") * join(chars[start:stop]) *
                  (stop < nch ? "\u2026" : "")
        caret = col - start + 1 + (start > 1 ? 1 : 0)
    end
    return JsonParseError(msg, p, line, col, context, caret)
end

function _validate_utf8(b::Vector{UInt8})
    i = 1
    n = length(b)
    while i <= n
        len = _utf8_len(b, i)
        len == 0 && throw(_make_error(b, i, "invalid UTF-8 byte sequence"))
        i += len
    end
    return nothing
end

# ---------------------------------------------------------------------------
# Parser
# ---------------------------------------------------------------------------

mutable struct Parser
    b::Vector{UInt8}
    pos::Int          # 1-based index of the next byte to consume
    max_depth::Int
end

@inline _ateof(p::Parser) = p.pos > length(p.b)
@inline _peek(p::Parser) = p.b[p.pos]  # call only when !_ateof(p)

_err(p::Parser, msg::String) = throw(_make_error(p.b, p.pos, msg))
_errat(p::Parser, pos::Int, msg::String) = throw(_make_error(p.b, pos, msg))

function _skip_ws(p::Parser)
    b = p.b
    n = length(b)
    while p.pos <= n
        c = b[p.pos]
        if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D
            p.pos += 1
        else
            break
        end
    end
    return nothing
end

@inline _is_digit(c::UInt8) = 0x30 <= c <= 0x39

"""
    parse(s::AbstractString; max_depth::Int=100) -> JsonValue

Parse JSON text `s` into the FormerHorse value model:
objects become `Dict{String,Any}`, arrays `Vector{Any}`, strings `String`,
integers `Int64` (or `BigInt` when the literal does not fit in `Int64` —
exact, never silently `Float64`), numbers with `.`/`e` become `Float64`,
`true`/`false` become `Bool`, `null` becomes `nothing`.

Throws `JsonParseError` (with byte position and context) on any malformed
input: duplicate object keys, trailing garbage, leading zeros, lone
surrogates, unescaped control characters, invalid UTF-8, out-of-range float
literals, or nesting deeper than `max_depth`. `max_depth` must lie in
`0:$MAX_DEPTH_LIMIT` (`ArgumentError` otherwise); `max_depth=0` admits only
top-level scalars.
"""
function parse(s::AbstractString; max_depth::Int=100)::JsonValue
    if !(0 <= max_depth <= MAX_DEPTH_LIMIT)
        throw(ArgumentError("max_depth must be between 0 and $MAX_DEPTH_LIMIT, got $max_depth"))
    end
    b = collect(codeunits(String(s)))
    _validate_utf8(b)
    p = Parser(b, 1, max_depth)
    v = _parse_value(p, 0)
    _skip_ws(p)
    if !_ateof(p)
        _err(p, "trailing characters after top-level JSON value")
    end
    return v
end

function _parse_value(p::Parser, depth::Int)::JsonValue
    _skip_ws(p)
    if _ateof(p)
        _err(p, "unexpected end of input, expected a JSON value")
    end
    c = _peek(p)
    if c == UInt8('{')
        return _parse_object(p, depth)
    elseif c == UInt8('[')
        return _parse_array(p, depth)
    elseif c == UInt8('"')
        return _parse_string(p)
    elseif c == UInt8('t')
        _parse_literal(p, "true")
        return true
    elseif c == UInt8('f')
        _parse_literal(p, "false")
        return false
    elseif c == UInt8('n')
        _parse_literal(p, "null")
        return nothing
    elseif c == UInt8('-') || _is_digit(c)
        return _parse_number(p)
    else
        _err(p, "unexpected character $(repr(Char(c))), expected a JSON value")
    end
end

function _check_depth(p::Parser, depth::Int)
    if depth + 1 > p.max_depth
        _err(p, "maximum nesting depth ($(p.max_depth)) exceeded")
    end
    return nothing
end

function _parse_object(p::Parser, depth::Int)::Dict{String,Any}
    _check_depth(p, depth)
    p.pos += 1  # consume '{'
    obj = Dict{String,Any}()
    _skip_ws(p)
    if !_ateof(p) && _peek(p) == UInt8('}')
        p.pos += 1
        return obj
    end
    while true
        _skip_ws(p)
        if _ateof(p)
            _err(p, "unexpected end of input in object, expected a string key")
        end
        if _peek(p) != UInt8('"')
            _err(p, "expected a string object key")
        end
        key_pos = p.pos
        key = _parse_string(p)
        if haskey(obj, key)
            _errat(p, key_pos, "duplicate object key $(repr(key))")
        end
        _skip_ws(p)
        if _ateof(p) || _peek(p) != UInt8(':')
            _err(p, "expected ':' after object key $(repr(key))")
        end
        p.pos += 1
        obj[key] = _parse_value(p, depth + 1)
        _skip_ws(p)
        if _ateof(p)
            _err(p, "unexpected end of input in object, expected ',' or '}'")
        end
        c = _peek(p)
        if c == UInt8(',')
            p.pos += 1
        elseif c == UInt8('}')
            p.pos += 1
            return obj
        else
            _err(p, "expected ',' or '}' in object")
        end
    end
end

function _parse_array(p::Parser, depth::Int)::Vector{Any}
    _check_depth(p, depth)
    p.pos += 1  # consume '['
    arr = Any[]
    _skip_ws(p)
    if !_ateof(p) && _peek(p) == UInt8(']')
        p.pos += 1
        return arr
    end
    while true
        push!(arr, _parse_value(p, depth + 1))
        _skip_ws(p)
        if _ateof(p)
            _err(p, "unexpected end of input in array, expected ',' or ']'")
        end
        c = _peek(p)
        if c == UInt8(',')
            p.pos += 1
        elseif c == UInt8(']')
            p.pos += 1
            return arr
        else
            _err(p, "expected ',' or ']' in array")
        end
    end
end

function _parse_literal(p::Parser, lit::String)
    start = p.pos
    for expected in codeunits(lit)
        if _ateof(p) || _peek(p) != expected
            _errat(p, start, "invalid literal, expected \"$lit\"")
        end
        p.pos += 1
    end
    return nothing
end

function _parse_number(p::Parser)::Union{Int64,BigInt,Float64}
    start = p.pos
    negative = false
    if _peek(p) == UInt8('-')
        negative = true
        p.pos += 1
        if _ateof(p)
            _err(p, "unexpected end of input in number")
        end
    end
    # Integer part: 0 | [1-9][0-9]*
    int_start = p.pos
    c = _peek(p)
    if c == UInt8('0')
        p.pos += 1
        if !_ateof(p) && _is_digit(_peek(p))
            _err(p, "leading zeros are not allowed in numbers")
        end
    elseif 0x31 <= c <= 0x39
        while !_ateof(p) && _is_digit(_peek(p))
            p.pos += 1
        end
    else
        _err(p, "invalid number")
    end
    int_len = p.pos - int_start
    lead_zeros = 0
    seen_nonzero = false
    for i in int_start:p.pos - 1
        if !seen_nonzero
            if p.b[i] == UInt8('0')
                lead_zeros += 1
            else
                seen_nonzero = true
            end
        end
    end
    is_float = false
    # Fraction part
    if !_ateof(p) && _peek(p) == UInt8('.')
        is_float = true
        p.pos += 1
        if _ateof(p) || !_is_digit(_peek(p))
            _err(p, "expected a digit after the decimal point")
        end
        while !_ateof(p) && _is_digit(_peek(p))
            if !seen_nonzero
                if _peek(p) == UInt8('0')
                    lead_zeros += 1
                else
                    seen_nonzero = true
                end
            end
            p.pos += 1
        end
    end
    # Exponent part
    exp_val = BigInt(0)
    if !_ateof(p) && (_peek(p) == UInt8('e') || _peek(p) == UInt8('E'))
        is_float = true
        p.pos += 1
        exp_start = p.pos
        if !_ateof(p) && (_peek(p) == UInt8('+') || _peek(p) == UInt8('-'))
            p.pos += 1
        end
        if _ateof(p) || !_is_digit(_peek(p))
            _err(p, "expected a digit in the exponent")
        end
        while !_ateof(p) && _is_digit(_peek(p))
            p.pos += 1
        end
        exp_text = String(p.b[exp_start:p.pos - 1])
        # Clamp absurd exponents: only the rough magnitude matters below.
        exp_val = length(exp_text) > 18 ?
            BigInt(startswith(exp_text, "-") ? -1 : 1) * (p.pos - start + 1000) :
            Base.parse(BigInt, exp_text)
    end
    token = String(p.b[start:p.pos - 1])
    if !is_float
        v = Base.tryparse(Int64, token)
        v !== nothing && return v
        return Base.parse(BigInt, token)  # grammar already validated; exact
    end
    v = Base.tryparse(Float64, token)
    if v === nothing
        # Grammar is valid, so tryparse failed only on range: overflow
        # (would be Inf) or underflow (would round to zero). The decimal
        # exponent of the leading digit, E, separates the two: overflow
        # needs E >= 308, underflow-to-zero needs E <= -324.
        E = exp_val + int_len - 1 - lead_zeros
        if E >= 0
            _errat(p, start, "number $token is outside the finite Float64 range")
        end
        return negative ? -0.0 : 0.0  # correct IEEE rounding of the literal
    end
    if !isfinite(v)
        _errat(p, start, "number $token is outside the finite Float64 range")
    end
    return v
end

function _hexval(c::UInt8)::Int
    if 0x30 <= c <= 0x39
        return Int(c - 0x30)
    elseif 0x61 <= c <= 0x66
        return Int(c - 0x61) + 10
    elseif 0x41 <= c <= 0x46
        return Int(c - 0x41) + 10
    end
    return -1
end

function _parse_hex4(p::Parser, esc_pos::Int)::Int
    v = 0
    for _ in 1:4
        if _ateof(p)
            _errat(p, esc_pos, "unterminated \\u escape in string")
        end
        d = _hexval(_peek(p))
        if d < 0
            _err(p, "invalid hex digit in \\u escape")
        end
        v = (v << 4) | d
        p.pos += 1
    end
    return v
end

function _parse_unicode_escape(p::Parser, esc_pos::Int)::Char
    hi = _parse_hex4(p, esc_pos)
    if 0xD800 <= hi <= 0xDBFF
        # High surrogate: a \uDC00-\uDFFF escape must follow immediately.
        if p.pos + 1 <= length(p.b) &&
           p.b[p.pos] == UInt8('\\') && p.b[p.pos + 1] == UInt8('u')
            p.pos += 2
            lo = _parse_hex4(p, esc_pos)
            if !(0xDC00 <= lo <= 0xDFFF)
                _errat(p, esc_pos, "high surrogate not followed by a low surrogate")
            end
            return Char(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00))
        end
        _errat(p, esc_pos, "lone high surrogate in string escape")
    elseif 0xDC00 <= hi <= 0xDFFF
        _errat(p, esc_pos, "lone low surrogate in string escape")
    end
    return Char(hi)
end

function _parse_string(p::Parser)::String
    # Caller guarantees _peek(p) == '"'. Input is pre-validated UTF-8, so
    # raw bytes >= 0x80 can be copied through verbatim.
    p.pos += 1  # consume opening quote
    io = IOBuffer()
    while true
        if _ateof(p)
            _err(p, "unterminated string")
        end
        c = _peek(p)
        if c == UInt8('"')
            p.pos += 1
            return String(take!(io))
        elseif c == UInt8('\\')
            esc_pos = p.pos
            p.pos += 1
            if _ateof(p)
                _errat(p, esc_pos, "unterminated escape in string")
            end
            e = _peek(p)
            p.pos += 1
            if e == UInt8('"')
                write(io, UInt8('"'))
            elseif e == UInt8('\\')
                write(io, UInt8('\\'))
            elseif e == UInt8('/')
                write(io, UInt8('/'))
            elseif e == UInt8('b')
                write(io, 0x08)
            elseif e == UInt8('f')
                write(io, 0x0C)
            elseif e == UInt8('n')
                write(io, 0x0A)
            elseif e == UInt8('r')
                write(io, 0x0D)
            elseif e == UInt8('t')
                write(io, 0x09)
            elseif e == UInt8('u')
                write(io, _parse_unicode_escape(p, esc_pos))
            else
                _errat(p, esc_pos, "invalid escape character $(repr(Char(e))) in string")
            end
        elseif c < 0x20
            _err(p, "unescaped control character in string")
        else
            write(io, c)
            p.pos += 1
        end
    end
end

# ---------------------------------------------------------------------------
# Writer
# ---------------------------------------------------------------------------

"""
    stringify(x; indent::Int=0) -> String

Serialize `x` to JSON text. Supported: `AbstractDict` with string keys
(written sorted by key, so output is deterministic), `AbstractVector`,
`AbstractString`, `Integer` (including `BigInt`), `AbstractFloat` (converted
to `Float64`, written in shortest round-trip form), `Bool`, and `nothing`
(written as `null`). Anything else throws `ArgumentError`, as do `NaN`/`Inf`
(JSON has no such values), non-string dict keys, invalid UTF-8 strings, and
structures nested deeper than $MAX_DEPTH_LIMIT levels (which also catches
cycles). With `indent > 0` the output is pretty-printed with that many
spaces per level; empty containers stay `{}`/`[]`.
"""
function stringify(x; indent::Int=0)::String
    indent < 0 && throw(ArgumentError("indent must be >= 0, got $indent"))
    io = IOBuffer()
    _write_value(io, x, indent, 0)
    return String(take!(io))
end

function _write_value(io::IO, x, indent::Int, level::Int)
    if x === nothing
        print(io, "null")
    elseif x isa Bool
        print(io, x ? "true" : "false")
    elseif x isa Integer
        print(io, x)
    elseif x isa AbstractFloat
        xf = Float64(x)
        isfinite(xf) || throw(ArgumentError("cannot stringify non-finite float $xf as JSON"))
        print(io, repr(xf))
    elseif x isa AbstractString
        _write_string(io, String(x))
    elseif x isa AbstractDict
        _write_object(io, x, indent, level)
    elseif x isa AbstractVector
        _write_array(io, x, indent, level)
    else
        throw(ArgumentError("unsupported type for JSON stringify: $(typeof(x))"))
    end
    return nothing
end

function _check_write_depth(level::Int)
    if level + 1 > MAX_DEPTH_LIMIT
        throw(ArgumentError(
            "value nested deeper than $MAX_DEPTH_LIMIT levels (possible cycle)"))
    end
    return nothing
end

function _write_object(io::IO, x::AbstractDict, indent::Int, level::Int)
    _check_write_depth(level)
    pairs_sorted = Pair{String,Any}[]
    for (k, v) in x
        k isa AbstractString || throw(ArgumentError(
            "JSON object keys must be strings, got $(typeof(k))"))
        push!(pairs_sorted, String(k) => v)
    end
    sort!(pairs_sorted; by=first)
    print(io, '{')
    if !isempty(pairs_sorted)
        for (i, (k, v)) in enumerate(pairs_sorted)
            i > 1 && print(io, ',')
            indent > 0 && print(io, '\n', " "^(indent * (level + 1)))
            _write_string(io, k)
            print(io, indent > 0 ? ": " : ":")
            _write_value(io, v, indent, level + 1)
        end
        indent > 0 && print(io, '\n', " "^(indent * level))
    end
    print(io, '}')
    return nothing
end

function _write_array(io::IO, x::AbstractVector, indent::Int, level::Int)
    _check_write_depth(level)
    print(io, '[')
    if !isempty(x)
        for (i, v) in enumerate(x)
            i > 1 && print(io, ',')
            indent > 0 && print(io, '\n', " "^(indent * (level + 1)))
            _write_value(io, v, indent, level + 1)
        end
        indent > 0 && print(io, '\n', " "^(indent * level))
    end
    print(io, ']')
    return nothing
end

function _write_string(io::IO, s::String)
    isvalid(s) || throw(ArgumentError("cannot stringify a string that is not valid UTF-8"))
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\b'
            print(io, "\\b")
        elseif c == '\f'
            print(io, "\\f")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif c < ' '
            print(io, "\\u", string(UInt32(c); base=16, pad=4))
        else
            print(io, c)
        end
    end
    print(io, '"')
    return nothing
end

# ---------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------

"""
    parse_file(path; max_depth::Int=100) -> JsonValue

Read `path` and [`parse`](@ref) its contents. A missing/unreadable file
throws the usual `SystemError`; malformed JSON throws `JsonParseError` with
the file path prepended to the message.
"""
function parse_file(path::AbstractString; max_depth::Int=100)::JsonValue
    text = read(path, String)
    try
        return parse(text; max_depth=max_depth)
    catch e
        if e isa JsonParseError
            throw(JsonParseError("in file $(repr(path)): " * e.msg,
                                 e.pos, e.line, e.col, e.context, e.caret))
        end
        rethrow()
    end
end

"""
    write_file(path, x; indent::Int=0) -> path

Write [`stringify`](@ref)`(x)` followed by a newline to `path` (plain write;
atomicity is `Fs`'s job, not `Json`'s). Returns `path`.
"""
function write_file(path::AbstractString, x; indent::Int=0)
    write(path, stringify(x; indent=indent), "\n")
    return path
end

# ---------------------------------------------------------------------------
# Accessors (fail-closed: missing key -> KeyError, wrong type -> ArgumentError)
# ---------------------------------------------------------------------------

function _type_name(v)::String
    v === nothing && return "null"
    v isa Bool && return "boolean"
    v isa AbstractDict && return "object"
    v isa AbstractVector && return "array"
    v isa AbstractString && return "string"
    v isa Integer && return "integer"
    v isa AbstractFloat && return "float"
    return string(typeof(v))
end

function _get(obj::AbstractDict, key::AbstractString)
    haskey(obj, key) || throw(KeyError(key))
    return obj[key]
end

function _wrong_type(key::AbstractString, expected::String, v)
    throw(ArgumentError(
        "key $(repr(key)): expected $expected, got $(_type_name(v))"))
end

"""
    get_str(obj, key) -> String

Return `obj[key]` as a `String`. Throws `KeyError` if the key is missing and
`ArgumentError` if the value is not a string. No silent defaults.
"""
function get_str(obj::AbstractDict, key::AbstractString)::String
    v = _get(obj, key)
    v isa AbstractString || _wrong_type(key, "string", v)
    return String(v)
end

"""
    get_int(obj, key) -> Int64

Return `obj[key]` as an `Int64`. Throws `KeyError` if missing, and
`ArgumentError` if the value is not an integer or does not fit in `Int64`
(use [`get_bigint`](@ref) for exact big values). Booleans and floats —
including integral floats like `3.0` — are rejected, never coerced.
"""
function get_int(obj::AbstractDict, key::AbstractString)::Int64
    v = _get(obj, key)
    if v isa Bool || !(v isa Integer)
        _wrong_type(key, "integer", v)
    end
    if typemin(Int64) <= v <= typemax(Int64)
        return Int64(v)
    end
    throw(ArgumentError(
        "key $(repr(key)): integer $v does not fit in Int64; use get_bigint"))
end

"""
    get_bigint(obj, key) -> BigInt

Return `obj[key]` as a `BigInt`. Throws `KeyError` if missing and
`ArgumentError` if the value is not an integer.
"""
function get_bigint(obj::AbstractDict, key::AbstractString)::BigInt
    v = _get(obj, key)
    if v isa Bool || !(v isa Integer)
        _wrong_type(key, "integer", v)
    end
    return BigInt(v)
end

"""
    get_float(obj, key) -> Float64

Return `obj[key]` as a `Float64`. Throws `KeyError` if missing and
`ArgumentError` if the value is not a float. Integers are rejected, never
silently converted — use [`get_int`](@ref) for those.
"""
function get_float(obj::AbstractDict, key::AbstractString)::Float64
    v = _get(obj, key)
    v isa AbstractFloat || _wrong_type(key, "float", v)
    return Float64(v)
end

"""
    get_bool(obj, key) -> Bool

Return `obj[key]` as a `Bool`. Throws `KeyError` if missing and
`ArgumentError` if the value is not a boolean.
"""
function get_bool(obj::AbstractDict, key::AbstractString)::Bool
    v = _get(obj, key)
    v isa Bool || _wrong_type(key, "boolean", v)
    return v
end

"""
    get_obj(obj, key) -> Dict{String,Any}

Return `obj[key]` as a JSON object. Throws `KeyError` if missing and
`ArgumentError` if the value is not an object (or has non-string keys).
"""
function get_obj(obj::AbstractDict, key::AbstractString)::Dict{String,Any}
    v = _get(obj, key)
    v isa AbstractDict || _wrong_type(key, "object", v)
    out = Dict{String,Any}()
    for (k, val) in v
        k isa AbstractString || throw(ArgumentError(
            "key $(repr(key)): object has a non-string key of type $(typeof(k))"))
        out[String(k)] = val
    end
    return out
end

"""
    get_arr(obj, key) -> Vector{Any}

Return `obj[key]` as a JSON array. Throws `KeyError` if missing and
`ArgumentError` if the value is not an array.
"""
function get_arr(obj::AbstractDict, key::AbstractString)::Vector{Any}
    v = _get(obj, key)
    v isa AbstractVector || _wrong_type(key, "array", v)
    return Any[x for x in v]
end

# Optional accessors: the default applies only when the key is *missing*.
# A present-but-wrong-typed value still throws ArgumentError (fail-closed).

"""Like [`get_str`](@ref), but returns `default` when `key` is missing. A present non-string value still throws `ArgumentError`."""
function opt_str(obj::AbstractDict, key::AbstractString, default::AbstractString)::String
    haskey(obj, key) || return String(default)
    return get_str(obj, key)
end

"""Like [`get_int`](@ref), but returns `default` when `key` is missing. A present non-integer (or out-of-range) value still throws `ArgumentError`."""
function opt_int(obj::AbstractDict, key::AbstractString, default::Integer)::Int64
    haskey(obj, key) || return Int64(default)
    return get_int(obj, key)
end

"""Like [`get_float`](@ref), but returns `default` when `key` is missing. A present non-float value still throws `ArgumentError`."""
function opt_float(obj::AbstractDict, key::AbstractString, default::Real)::Float64
    haskey(obj, key) || return Float64(default)
    return get_float(obj, key)
end

"""Like [`get_bool`](@ref), but returns `default` when `key` is missing. A present non-boolean value still throws `ArgumentError`."""
function opt_bool(obj::AbstractDict, key::AbstractString, default::Bool)::Bool
    haskey(obj, key) || return default
    return get_bool(obj, key)
end

"""Like [`get_obj`](@ref), but returns `default` when `key` is missing. A present non-object value still throws `ArgumentError`."""
function opt_obj(obj::AbstractDict, key::AbstractString, default::AbstractDict)::Dict{String,Any}
    haskey(obj, key) || return get_obj(Dict{String,Any}("v" => default), "v")
    return get_obj(obj, key)
end

"""Like [`get_arr`](@ref), but returns `default` when `key` is missing. A present non-array value still throws `ArgumentError`."""
function opt_arr(obj::AbstractDict, key::AbstractString, default::AbstractVector)::Vector{Any}
    haskey(obj, key) || return Any[x for x in default]
    return get_arr(obj, key)
end

end # module Json
