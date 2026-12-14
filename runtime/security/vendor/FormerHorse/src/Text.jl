"""
    Text

Text glue for FormerHorse: brace templating, newline normalization,
Unicode-safe truncation, and small string conveniences.

Doctrine: [`render`](@ref) fails closed — a missing key or a malformed
template throws `ArgumentError` naming the problem, never a silently
half-rendered string. The `strip_prefix`/`strip_suffix` pair are documented
conveniences, not gates: they return the input unchanged when the affix is
absent.
"""
module Text

using Unicode

export render, normalize_newlines, truncate_chars, lines_of
export strip_prefix, strip_suffix

"""
    render(template, vars::AbstractDict) -> String

Substitute `{key}` placeholders in `template` with values from `vars`.

- `{{` renders a literal `{`; `}}` renders a literal `}`.
- Keys are literal text up to the closing `}`: no format specs, no
  whitespace trimming (`{ k }` looks up the key `" k "`), no nesting, no
  evaluation of any kind.
- Lookup tries the string key first, then the corresponding `Symbol` key
  (so both `Dict("name" => …)` and `Dict(:name => …)` work; if both are
  present the string key wins). Values are rendered with `string(...)`.
- A missing key throws `ArgumentError` naming the key. A `nothing` value
  also throws — rendering the word `"nothing"` into output is a bug, not a
  fallback. Malformed templates throw `ArgumentError`: a lone `}`, an
  unterminated `{`, an empty `{}`, or a `{` inside a placeholder.
- The template must be valid UTF-8.
"""
function render(template::AbstractString, vars::AbstractDict)
    t = String(template)
    isvalid(t) || throw(ArgumentError("render: template is not valid UTF-8"))
    io = IOBuffer()
    i, n = firstindex(t), lastindex(t)
    while i <= n
        c = t[i]
        if c == '{'
            j = nextind(t, i)
            if j <= n && t[j] == '{'
                write(io, '{')
                i = nextind(t, j)
            else
                k = j
                while k <= n && t[k] != '}' && t[k] != '{'
                    k = nextind(t, k)
                end
                k > n && throw(ArgumentError("render: unterminated '{' in template"))
                t[k] == '{' && throw(ArgumentError("render: nested '{' inside placeholder"))
                k == j && throw(ArgumentError("render: empty placeholder {}"))
                key = String(SubString(t, j, prevind(t, k)))
                write(io, _render_value(vars, key))
                i = nextind(t, k)
            end
        elseif c == '}'
            j = nextind(t, i)
            if j <= n && t[j] == '}'
                write(io, '}')
                i = nextind(t, j)
            else
                throw(ArgumentError("render: unmatched '}' in template (use '}}' for a literal brace)"))
            end
        else
            write(io, c)
            i = nextind(t, i)
        end
    end
    return String(take!(io))
end

function _render_value(vars::AbstractDict, key::String)
    val = if haskey(vars, key)
        vars[key]
    elseif haskey(vars, Symbol(key))
        vars[Symbol(key)]
    else
        throw(ArgumentError("render: missing key $(repr(key))"))
    end
    val === nothing && throw(ArgumentError("render: value for key $(repr(key)) is nothing"))
    return string(val)
end

"""
    normalize_newlines(s) -> String

Convert all newline conventions in `s` to LF: CRLF and lone CR both become
`\\n`. No trailing newline is added or removed.
"""
function normalize_newlines(s::AbstractString)
    return replace(replace(String(s), "\r\n" => "\n"), '\r' => '\n')
end

"""
    truncate_chars(s, n; ellipsis="…") -> String

Truncate `s` to at most `n` characters, appending `ellipsis` when (and only
when) truncation actually happens. The ellipsis counts toward the `n`
budget. A string already within budget is returned unchanged.

"Character" here means a Unicode **grapheme cluster** (UAX #29, via
`Unicode.graphemes`) — what a reader sees as one character. Truncation
therefore never splits a codepoint, never separates a combining accent from
its base letter, and never tears a ZWJ emoji sequence (👨‍👩‍👧 is one
character) or a flag pair apart. The trade-off versus codepoint counting:
grapheme segmentation follows the Unicode version of the running Julia, so
exotic new emoji may segment differently across Julia versions.

Edge cases: `n == 0` returns `""`; negative `n` throws `ArgumentError`. If
`n` is smaller than the ellipsis itself, the result is the first `n`
graphemes of the ellipsis (truncation is still signalled, content yields).
`ellipsis=""` gives a plain cut with no marker. Invalid UTF-8 in `s` or
`ellipsis` throws `ArgumentError`.
"""
function truncate_chars(s::AbstractString, n::Integer; ellipsis::AbstractString="…")
    n < 0 && throw(ArgumentError("truncate_chars: n must be >= 0, got $n"))
    str = String(s)
    isvalid(str) || throw(ArgumentError("truncate_chars: input is not valid UTF-8"))
    ell = String(ellipsis)
    isvalid(ell) || throw(ArgumentError("truncate_chars: ellipsis is not valid UTF-8"))
    gs = collect(Unicode.graphemes(str))
    length(gs) <= n && return str
    n == 0 && return ""
    nn = Int(n)  # safe: n < length(gs) here, so n fits in memory-sized Int
    egs = collect(Unicode.graphemes(ell))
    budget = nn - length(egs)
    budget < 0 && return join(egs[1:nn])
    return join(gs[1:budget]) * ell
end

"""
    lines_of(s) -> Vector{String}

Split `s` into lines without their terminators. CRLF and lone CR are treated
as line endings (via [`normalize_newlines`](@ref)). Semantics follow
Python's `splitlines` on the common cases: a trailing newline does not
produce a final empty line (`"a\\nb\\n"` → `["a", "b"]`), interior empty
lines are preserved (`"a\\n\\nb"` → `["a", "", "b"]`), `"\\n"` is one empty
line (`[""]`), and `""` is zero lines (`String[]`).
"""
function lines_of(s::AbstractString)
    str = normalize_newlines(s)
    isempty(str) && return String[]
    parts = split(str, '\n'; keepempty=true)
    endswith(str, '\n') && pop!(parts)
    return String.(parts)
end

"""
    strip_prefix(s, p) -> String

Return `s` with prefix `p` removed if present; otherwise return `s`
unchanged. A convenience, not a gate: absence of the prefix is not an error.
An empty `p` returns `s` unchanged.
"""
function strip_prefix(s::AbstractString, p::AbstractString)
    str, pre = String(s), String(p)
    startswith(str, pre) || return str
    return String(chop(str; head=length(pre), tail=0))
end

"""
    strip_suffix(s, p) -> String

Return `s` with suffix `p` removed if present; otherwise return `s`
unchanged. A convenience, not a gate: absence of the suffix is not an error.
An empty `p` returns `s` unchanged.
"""
function strip_suffix(s::AbstractString, p::AbstractString)
    str, suf = String(s), String(p)
    endswith(str, suf) || return str
    return String(chop(str; head=0, tail=length(suf)))
end

end # module Text
