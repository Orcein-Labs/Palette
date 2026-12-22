//! Keysym mapping helpers for direct RemoteDesktop keyboard injection.
//! Maps ASCII/Unicode scalar values and common named keys to X11 keysyms
//! so typing never touches the user's clipboard.

/// Convert a single Unicode character to its X11 keysym.
pub fn char_to_keysym(c: char) -> Option<i32> {
    match c {
        '\n' | '\r' => Some(0xFF0D), // Return
        '\t' => Some(0xFF09),        // Tab
        '\x08' => Some(0xFF08),      // BackSpace
        '\x1b' => Some(0xFF1B),      // Escape
        '\x7f' => Some(0xFFFF),      // Delete
        ' '..='~' => Some(c as i32), // Latin-1 ASCII maps 1:1
        c => {
            let cp = c as u32;
            if (0x00A0..=0x00FF).contains(&cp) {
                Some(cp as i32)
            } else if (0x0100..=0x10FFFF).contains(&cp) {
                Some((0x0100_0000 | cp) as i32)
            } else {
                None
            }
        }
    }
}

/// Convert a named key (case-insensitive for aliases, exact match preferred)
/// or single character to its X11 keysym.
pub fn named_key_to_keysym(name: &str) -> Option<i32> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return None;
    }

    // Single Unicode character fast path.
    let mut chars = trimmed.chars();
    if let (Some(ch), None) = (chars.next(), chars.next()) {
        return char_to_keysym(ch);
    }

    let ks = match trimmed.to_ascii_lowercase().as_str() {
        "return" | "enter" => 0xFF0D,
        "tab" => 0xFF09,
        "escape" | "esc" => 0xFF1B,
        "backspace" | "bksp" => 0xFF08,
        "delete" | "del" => 0xFFFF,
        "insert" | "ins" => 0xFF63,
        "space" => 0x0020,
        "home" => 0xFF50,
        "left" => 0xFF51,
        "up" => 0xFF52,
        "right" => 0xFF53,
        "down" => 0xFF54,
        "page_up" | "pageup" | "prior" => 0xFF55,
        "page_down" | "pagedown" | "next" => 0xFF56,
        "end" => 0xFF57,
        "shift_l" | "shift" | "lshift" => 0xFFE1,
        "shift_r" | "rshift" => 0xFFE2,
        "control_l" | "control" | "ctrl" | "ctrl_l" | "lctrl" => 0xFFE3,
        "control_r" | "ctrl_r" | "rctrl" => 0xFFE4,
        "caps_lock" | "capslock" => 0xFFE5,
        "meta_l" | "meta" => 0xFFE7,
        "meta_r" => 0xFFE8,
        "alt_l" | "alt" | "lalt" => 0xFFE9,
        "alt_r" | "ralt" => 0xFFEA,
        "super_l" | "super" | "win" | "cmd" | "lsuper" => 0xFFEB,
        "super_r" | "rsuper" => 0xFFEC,
        "menu" => 0xFF67,
        "print" | "printscreen" => 0xFF61,
        "f1" => 0xFFBE,
        "f2" => 0xFFBF,
        "f3" => 0xFFC0,
        "f4" => 0xFFC1,
        "f5" => 0xFFC2,
        "f6" => 0xFFC3,
        "f7" => 0xFFC4,
        "f8" => 0xFFC5,
        "f9" => 0xFFC6,
        "f10" => 0xFFC7,
        "f11" => 0xFFC8,
        "f12" => 0xFFC9,
        "plus" => 0x002B,
        "minus" => 0x002D,
        "equal" => 0x003D,
        "slash" => 0x002F,
        "backslash" => 0x005C,
        "comma" => 0x002C,
        "period" => 0x002E,
        "semicolon" => 0x003B,
        "apostrophe" => 0x0027,
        "grave" => 0x0060,
        "bracketleft" => 0x005B,
        "bracketright" => 0x005D,
        _ => return None,
    };
    Some(ks)
}

/// Returns true if the keysym is a modifier key held across a hotkey chord.
pub fn is_modifier_keysym(ks: i32) -> bool {
    matches!(
        ks,
        0xFFE1..=0xFFE4 | 0xFFE7..=0xFFEC
    )
}
