// SPDX-License-Identifier: MIT

//! Small, allocation-free XML property-list reader.
//!
//! pearBoot needs the same metadata at build time (to generate the embedded
//! kext manifest) and at run time (to read an OpenCore-style config.plist and
//! kext Info.plists from the ESP). Both environments are `no_std`, so instead
//! of materialising a tree this parser returns cheap views over the original
//! XML bytes. Dictionaries and arrays re-parse their own slice when iterated,
//! which keeps the code compact and every read bounded by the input.
//!
//! Only XML plists are accepted. That is what kexts and OpenCore
//! configurations ship; binary plists return [`Error::Unsupported`] instead
//! of being silently misread.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    UnexpectedEof,
    InvalidSyntax,
    Unsupported,
    UnknownElement,
    MissingValue,
    TrailingData,
    DepthExceeded,
    OutputTooSmall,
    InvalidEntity,
}

const MAX_DEPTH: usize = 64;

#[derive(Clone, Copy)]
pub struct Document<'a> {
    root: Node<'a>,
}

impl<'a> Document<'a> {
    pub fn parse(input: &'a [u8]) -> Result<Self, Error> {
        if input.starts_with(b"bplist00") {
            return Err(Error::Unsupported);
        }
        let mut parser = Parser {
            src: input,
            pos: 0,
            depth: 0,
        };
        // UTF-8 BOM, if present.
        if parser.src.starts_with(&[0xef, 0xbb, 0xbf]) {
            parser.pos = 3;
        }
        parser.skip_misc()?;
        if parser.peek_tag_name()? == Some("plist") {
            let tag = parser.read_tag()?;
            if tag.closing || tag.self_closing {
                return Err(Error::MissingValue);
            }
            let root = parser.parse_value()?;
            parser.skip_misc()?;
            parser.expect_close("plist")?;
            parser.skip_misc()?;
            if parser.pos != parser.src.len() {
                return Err(Error::TrailingData);
            }
            Ok(Self { root })
        } else {
            let root = parser.parse_value()?;
            parser.skip_misc()?;
            if parser.pos != parser.src.len() {
                return Err(Error::TrailingData);
            }
            Ok(Self { root })
        }
    }

    pub fn root(&self) -> Node<'a> {
        self.root
    }
}

#[derive(Debug, Clone, Copy)]
pub enum Node<'a> {
    Dict(Dict<'a>),
    Array(Array<'a>),
    String(&'a str),
    Integer(&'a str),
    Real(&'a str),
    Date(&'a str),
    Data(&'a str),
    Boolean(bool),
}

impl<'a> Node<'a> {
    pub fn as_dict(self) -> Option<Dict<'a>> {
        match self {
            Node::Dict(dict) => Some(dict),
            _ => None,
        }
    }

    pub fn as_array(self) -> Option<Array<'a>> {
        match self {
            Node::Array(array) => Some(array),
            _ => None,
        }
    }

    pub fn as_str_raw(self) -> Option<&'a str> {
        match self {
            Node::String(value) => Some(value),
            _ => None,
        }
    }

    pub fn as_bool(self) -> Option<bool> {
        match self {
            Node::Boolean(value) => Some(value),
            _ => None,
        }
    }

    pub fn as_integer(self) -> Option<i64> {
        let Node::Integer(raw) = self else {
            return None;
        };
        let raw = raw.trim();
        let (negative, digits) = match raw.as_bytes().first() {
            Some(b'-') => (true, &raw[1..]),
            _ => (false, raw),
        };
        if digits.is_empty() {
            return None;
        }
        let mut value = 0i64;
        for byte in digits.bytes() {
            if !byte.is_ascii_digit() {
                return None;
            }
            value = value
                .checked_mul(10)?
                .checked_add((byte - b'0') as i64)?;
        }
        Some(if negative { -value } else { value })
    }

    /// Decode a string node into `out` and return its length. Returns `None`
    /// if this node is not a string.
    pub fn decode_str(self, out: &mut [u8]) -> Result<Option<usize>, Error> {
        match self {
            Node::String(raw) => Ok(Some(unescape(raw, out)?)),
            _ => Ok(None),
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Dict<'a> {
    src: &'a [u8],
    /// First byte after the opening `<dict>` tag.
    start: usize,
    /// Offset of the closing `</dict>` tag.
    end: usize,
}

impl<'a> Dict<'a> {
    pub fn get(&self, key: &str) -> Option<Node<'a>> {
        for item in self.iter() {
            let Ok((raw_key, value)) = item else {
                return None;
            };
            if unescape_equals(raw_key, key) {
                return Some(value);
            }
        }
        None
    }

    /// Decode the string value for `key` into `out`.
    pub fn get_str(&self, key: &str, out: &mut [u8]) -> Result<Option<usize>, Error> {
        match self.get(key) {
            Some(value) => value.decode_str(out),
            None => Ok(None),
        }
    }

    pub fn iter(&self) -> DictIter<'a> {
        DictIter {
            parser: Parser {
                src: self.src,
                pos: self.start,
                depth: 0,
            },
            end: self.end,
            done: false,
        }
    }
}

pub struct DictIter<'a> {
    parser: Parser<'a>,
    end: usize,
    done: bool,
}

impl<'a> Iterator for DictIter<'a> {
    type Item = Result<(&'a str, Node<'a>), Error>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.done {
            return None;
        }
        if let Err(error) = self.parser.skip_misc() {
            self.done = true;
            return Some(Err(error));
        }
        if self.parser.pos >= self.end {
            self.done = true;
            return None;
        }
        let tag = match self.parser.read_tag() {
            Ok(tag) => tag,
            Err(error) => {
                self.done = true;
                return Some(Err(error));
            }
        };
        if tag.closing || tag.name != "key" {
            self.done = true;
            return Some(Err(Error::InvalidSyntax));
        }
        let key = if tag.self_closing {
            ""
        } else {
            match self.parser.read_text_until_close("key") {
                Ok(raw) => raw,
                Err(error) => {
                    self.done = true;
                    return Some(Err(error));
                }
            }
        };
        let value = match self.parser.parse_value() {
            Ok(value) => value,
            Err(error) => {
                self.done = true;
                return Some(Err(error));
            }
        };
        Some(Ok((key, value)))
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Array<'a> {
    src: &'a [u8],
    start: usize,
    end: usize,
}

impl<'a> Array<'a> {
    pub fn iter(&self) -> ArrayIter<'a> {
        ArrayIter {
            parser: Parser {
                src: self.src,
                pos: self.start,
                depth: 0,
            },
            end: self.end,
            done: false,
        }
    }
}

pub struct ArrayIter<'a> {
    parser: Parser<'a>,
    end: usize,
    done: bool,
}

impl<'a> Iterator for ArrayIter<'a> {
    type Item = Result<Node<'a>, Error>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.done {
            return None;
        }
        if let Err(error) = self.parser.skip_misc() {
            self.done = true;
            return Some(Err(error));
        }
        if self.parser.pos >= self.end {
            self.done = true;
            return None;
        }
        let value = match self.parser.parse_value() {
            Ok(value) => value,
            Err(error) => {
                self.done = true;
                return Some(Err(error));
            }
        };
        Some(Ok(value))
    }
}

struct Tag<'a> {
    name: &'a str,
    closing: bool,
    self_closing: bool,
}

struct Parser<'a> {
    src: &'a [u8],
    pos: usize,
    depth: usize,
}

impl<'a> Parser<'a> {
    fn rest(&self) -> &'a [u8] {
        &self.src[self.pos..]
    }

    fn skip_ws(&mut self) {
        while self.pos < self.src.len()
            && matches!(self.src[self.pos], b' ' | b'\t' | b'\r' | b'\n')
        {
            self.pos += 1;
        }
    }

    fn skip_misc(&mut self) -> Result<(), Error> {
        loop {
            self.skip_ws();
            if self.rest().starts_with(b"<!--") {
                let end = find_subslice(self.rest(), b"-->").ok_or(Error::UnexpectedEof)?;
                self.pos += end + 3;
            } else if self.rest().starts_with(b"<?") {
                let end = find_subslice(self.rest(), b"?>").ok_or(Error::UnexpectedEof)?;
                self.pos += end + 2;
            } else if self.rest().starts_with(b"<!DOCTYPE") {
                self.skip_doctype()?;
            } else {
                return Ok(());
            }
        }
    }

    fn skip_doctype(&mut self) -> Result<(), Error> {
        let mut i = self.pos + b"<!DOCTYPE".len();
        let mut bracket_depth = 0usize;
        let mut quote = 0u8;
        while i < self.src.len() {
            let byte = self.src[i];
            if quote != 0 {
                if byte == quote {
                    quote = 0;
                }
            } else {
                match byte {
                    b'\'' | b'"' => quote = byte,
                    b'[' => bracket_depth += 1,
                    b']' => bracket_depth = bracket_depth.saturating_sub(1),
                    b'>' if bracket_depth == 0 => {
                        self.pos = i + 1;
                        return Ok(());
                    }
                    _ => {}
                }
            }
            i += 1;
        }
        Err(Error::UnexpectedEof)
    }

    fn peek_tag_name(&self) -> Result<Option<&'a str>, Error> {
        let save = self.pos;
        // Do not mutate self through a shadow parser: construct a tiny copy of
        // the lightweight parser state.
        let mut probe = Parser {
            src: self.src,
            pos: save,
            depth: self.depth,
        };
        let result = match probe.read_tag() {
            Ok(tag) => Ok(Some(tag.name)),
            Err(_) => Err(Error::InvalidSyntax),
        };
        result
    }

    fn read_tag(&mut self) -> Result<Tag<'a>, Error> {
        if self.src.get(self.pos) != Some(&b'<') {
            return Err(Error::InvalidSyntax);
        }
        self.pos += 1;
        let mut closing = false;
        if self.src.get(self.pos) == Some(&b'/') {
            closing = true;
            self.pos += 1;
        }
        let name_start = self.pos;
        while self.pos < self.src.len() {
            let byte = self.src[self.pos];
            if byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-' || byte == b':' {
                self.pos += 1;
            } else {
                break;
            }
        }
        if self.pos == name_start {
            return Err(Error::InvalidSyntax);
        }
        let name = core::str::from_utf8(&self.src[name_start..self.pos])
            .map_err(|_| Error::InvalidSyntax)?;
        let mut quote = 0u8;
        let mut last_non_ws = 0u8;
        while self.pos < self.src.len() {
            let byte = self.src[self.pos];
            if quote != 0 {
                if byte == quote {
                    quote = 0;
                }
            } else if byte == b'\'' || byte == b'"' {
                quote = byte;
            } else if byte == b'>' {
                self.pos += 1;
                return Ok(Tag {
                    name,
                    closing,
                    self_closing: last_non_ws == b'/',
                });
            } else if !matches!(byte, b' ' | b'\t' | b'\r' | b'\n') {
                last_non_ws = byte;
            }
            self.pos += 1;
        }
        Err(Error::UnexpectedEof)
    }

    fn expect_close(&mut self, expected: &str) -> Result<(), Error> {
        let tag = self.read_tag()?;
        if !tag.closing || tag.name != expected || tag.self_closing {
            return Err(Error::InvalidSyntax);
        }
        Ok(())
    }

    fn read_text_until_close(&mut self, expected: &str) -> Result<&'a str, Error> {
        let start = self.pos;
        let mut i = self.pos;
        while i < self.src.len() {
            if self.src[i] == b'<' && self.src.get(i + 1) == Some(&b'/') {
                let text = core::str::from_utf8(&self.src[start..i])
                    .map_err(|_| Error::InvalidSyntax)?;
                self.pos = i;
                self.expect_close(expected)?;
                return Ok(text);
            }
            i += 1;
        }
        Err(Error::UnexpectedEof)
    }

    fn parse_value(&mut self) -> Result<Node<'a>, Error> {
        self.skip_misc()?;
        if self.depth >= MAX_DEPTH {
            return Err(Error::DepthExceeded);
        }
        self.depth += 1;
        let result = self.parse_value_inner();
        self.depth -= 1;
        result
    }

    fn parse_value_inner(&mut self) -> Result<Node<'a>, Error> {
        let tag = self.read_tag()?;
        if tag.closing {
            return Err(Error::InvalidSyntax);
        }
        match tag.name {
            "dict" => {
                if tag.self_closing {
                    return Ok(Node::Dict(Dict {
                        src: self.src,
                        start: self.pos,
                        end: self.pos,
                    }));
                }
                let start = self.pos;
                loop {
                    self.skip_misc()?;
                    let next = self.peek_tag_name()?;
                    let is_close = self.rest().starts_with(b"</dict");
                    if is_close {
                        if next != Some("dict") {
                            return Err(Error::InvalidSyntax);
                        }
                        let end = self.pos;
                        self.expect_close("dict")?;
                        return Ok(Node::Dict(Dict {
                            src: self.src,
                            start,
                            end,
                        }));
                    }
                    let key_tag = self.read_tag()?;
                    if key_tag.closing || key_tag.name != "key" {
                        return Err(Error::InvalidSyntax);
                    }
                    if !key_tag.self_closing {
                        self.read_text_until_close("key")?;
                    }
                    // Parse the value only to advance the cursor; iteration
                    // re-parses from the stored inner slice.
                    self.parse_value()?;
                }
            }
            "array" => {
                if tag.self_closing {
                    return Ok(Node::Array(Array {
                        src: self.src,
                        start: self.pos,
                        end: self.pos,
                    }));
                }
                let start = self.pos;
                loop {
                    self.skip_misc()?;
                    if self.rest().starts_with(b"</array") {
                        if self.peek_tag_name()? != Some("array") {
                            return Err(Error::InvalidSyntax);
                        }
                        let end = self.pos;
                        self.expect_close("array")?;
                        return Ok(Node::Array(Array {
                            src: self.src,
                            start,
                            end,
                        }));
                    }
                    self.parse_value()?;
                }
            }
            "string" | "key" => {
                if tag.self_closing {
                    Ok(Node::String(""))
                } else {
                    Ok(Node::String(self.read_text_until_close(tag.name)?))
                }
            }
            "integer" => {
                if tag.self_closing {
                    Ok(Node::Integer(""))
                } else {
                    Ok(Node::Integer(self.read_text_until_close("integer")?))
                }
            }
            "real" => {
                if tag.self_closing {
                    Ok(Node::Real(""))
                } else {
                    Ok(Node::Real(self.read_text_until_close("real")?))
                }
            }
            "date" => {
                if tag.self_closing {
                    Ok(Node::Date(""))
                } else {
                    Ok(Node::Date(self.read_text_until_close("date")?))
                }
            }
            "data" => {
                if tag.self_closing {
                    Ok(Node::Data(""))
                } else {
                    Ok(Node::Data(self.read_text_until_close("data")?))
                }
            }
            "true" | "false" => {
                let value = tag.name == "true";
                if !tag.self_closing {
                    self.skip_misc()?;
                    self.expect_close(tag.name)?;
                }
                Ok(Node::Boolean(value))
            }
            "plist" => {
                if tag.self_closing {
                    return Err(Error::MissingValue);
                }
                let value = self.parse_value()?;
                self.skip_misc()?;
                self.expect_close("plist")?;
                Ok(value)
            }
            _ => Err(Error::UnknownElement),
        }
    }
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

/// Decode XML character references from a raw plist string into `out`.
pub fn unescape(raw: &str, out: &mut [u8]) -> Result<usize, Error> {
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    let mut n = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            let end = bytes[i + 1..]
                .iter()
                .position(|&byte| byte == b';')
                .ok_or(Error::InvalidEntity)?
                + i
                + 1;
            let entity = &raw[i + 1..end];
            let character = match entity {
                "amp" => '&',
                "lt" => '<',
                "gt" => '>',
                "quot" => '"',
                "apos" => '\'',
                _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                    let value = u32::from_str_radix(&entity[2..], 16)
                        .map_err(|_| Error::InvalidEntity)?;
                    char::from_u32(value).ok_or(Error::InvalidEntity)?
                }
                _ if entity.starts_with('#') => {
                    let value = entity[1..]
                        .parse::<u32>()
                        .map_err(|_| Error::InvalidEntity)?;
                    char::from_u32(value).ok_or(Error::InvalidEntity)?
                }
                _ => return Err(Error::InvalidEntity),
            };
            let mut encoded = [0u8; 4];
            let encoded = character.encode_utf8(&mut encoded).as_bytes();
            if n + encoded.len() > out.len() {
                return Err(Error::OutputTooSmall);
            }
            out[n..n + encoded.len()].copy_from_slice(encoded);
            n += encoded.len();
            i = end + 1;
        } else {
            if n >= out.len() {
                return Err(Error::OutputTooSmall);
            }
            out[n] = bytes[i];
            n += 1;
            i += 1;
        }
    }
    Ok(n)
}

/// Compare a raw (possibly entity-escaped) plist key with a decoded key.
pub fn unescape_equals(raw: &str, expected: &str) -> bool {
    if !raw.contains('&') {
        return raw == expected;
    }
    let mut buffer = [0u8; 128];
    if expected.len() > buffer.len() {
        return false;
    }
    match unescape(raw, &mut buffer) {
        Ok(len) => &buffer[..len] == expected.as_bytes(),
        Err(_) => false,
    }
}
