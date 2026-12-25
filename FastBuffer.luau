--!strict
--!native
--!optimize 2

local FastBuffer = {}
local Writer = {}
local Reader = {}
Writer.__index = Writer
Reader.__index = Reader

FastBuffer.Version = "2.8.0-rc.1"

local DEFAULT_CAPACITY = 64
local DEFAULT_LIMIT = 16777216
local MAX_CAPACITY = 1073741824
local MAX_U32 = 4294967295
local MIN_I32 = -2147483648
local MAX_I32 = 2147483647
local MAX_VAR_BYTES = 5
local EMPTY = buffer.create(0)

type WriterState = { _data: buffer, _pos: number, _capacity: number, _limit: number, _fixed: boolean? }
type ReaderState = { _data: buffer, _pos: number, _start: number, _end: number, _limit: number }

local function checkInteger(value: number, minimum: number, maximum: number)
	if type(value) ~= "number" or not (value >= minimum and value <= maximum and value == math.floor(value)) then
		error("FastBuffer: integer out of range", 3)
	end
end

local function resize(self: WriterState, capacity: number)
	local pos = self._pos
	local data = if capacity == 0 then EMPTY else buffer.create(capacity)
	if pos > 0 then buffer.copy(data, 0, self._data, 0, pos) end
	self._data = data
	self._capacity = capacity
end

local function grow(self: WriterState, needed: number)
	if needed > self._limit then error("FastBuffer: write limit exceeded", 3) end
	local capacity = self._capacity * 2
	if capacity < DEFAULT_CAPACITY then capacity = DEFAULT_CAPACITY end
	if capacity < needed then capacity = needed end
	if capacity > self._limit then capacity = self._limit end
	resize(self, capacity)
end

local function ensureCapacity(self: WriterState, count: number): number
	local pos = self._pos
	local needed = pos + count
	if needed > self._capacity then grow(self, needed) end
	return pos
end

local function ensureReadable(self: ReaderState, pos: number, count: number)
	if count > self._end - pos then error("FastBuffer: truncated input", 3) end
end

local function varUIntSize(value: number): number
	if value < 128 then return 1 end
	if value < 16384 then return 2 end
	if value < 2097152 then return 3 end
	if value < 268435456 then return 4 end
	return 5
end

local function encodeVarUInt(data: buffer, pos: number, value: number): number
	-- Two little-endian groups, both with continuation bits set.
	while value >= 16384 do
		local low = bit32.band(value, 127)
		local high = bit32.extract(value, 7, 7)
		buffer.writeu16(data, pos, 0x8080 + low + high * 256)
		value = bit32.rshift(value, 14)
		pos += 2
	end
	if value < 128 then
		buffer.writeu8(data, pos, value)
		return pos + 1
	end
	buffer.writeu16(data, pos, 128 + bit32.band(value, 127) + bit32.rshift(value, 7) * 256)
	return pos + 2
end

local function decodeVarUInt(data: buffer, pos: number, last: number): (number, number)
	if pos >= last then error("FastBuffer: truncated input", 3) end
	local byte = buffer.readu8(data, pos)
	pos += 1
	if byte < 128 then return byte, pos end
	local value = byte - 128
	if pos >= last then error("FastBuffer: truncated input", 3) end
	byte = buffer.readu8(data, pos)
	pos += 1
	if byte == 0 then error("FastBuffer: non-canonical VarUInt", 3) end
	if byte < 128 then return value + byte * 128, pos end
	value += (byte - 128) * 128
	for shift = 14, 28, 7 do
		if pos >= last then error("FastBuffer: truncated input", 3) end
		byte = buffer.readu8(data, pos)
		pos += 1
		if shift == 28 and byte > 15 then error("FastBuffer: VarUInt overflow", 3) end
		if byte < 128 then
			if byte == 0 then error("FastBuffer: non-canonical VarUInt", 3) end
			return value + bit32.lshift(byte, shift), pos
		end
		value += bit32.lshift(byte - 128, shift)
	end
	error("FastBuffer: invalid VarUInt", 3)
end

local function writeEncoded(self: WriterState, value: number)
	local pos = self._pos
	if value < 128 then
		if pos == self._capacity then grow(self, pos + 1) end
		buffer.writeu8(self._data, pos, value)
		self._pos = pos + 1
		return
	end
	if pos + MAX_VAR_BYTES > self._capacity then
		ensureCapacity(self, varUIntSize(value))
	end
	self._pos = encodeVarUInt(self._data, pos, value)
end

local function writeLongPrefix(self: WriterState, pos: number, length: number): number
	if pos + length + MAX_VAR_BYTES > self._capacity then
		ensureCapacity(self, length + varUIntSize(length))
	end
	return encodeVarUInt(self._data, pos, length)
end

local function writePrefix(self: WriterState, length: number): number
	local pos = self._pos
	if length >= 128 then return writeLongPrefix(self, pos, length) end
	local needed = pos + length + 1
	if needed > self._capacity then grow(self, needed) end
	buffer.writeu8(self._data, pos, length)
	return pos + 1
end

local function readPrefix(self: ReaderState, maxBytes: number?, message: string): (number, number)
	local maximum = self._limit
	if maxBytes ~= nil then
		checkInteger(maxBytes, 0, maximum)
		maximum = maxBytes
	end
	local pos = self._pos
	if pos >= self._end then error("FastBuffer: truncated input", 3) end
	local length = buffer.readu8(self._data, pos)
	if length < 128 then
		pos += 1
	else
		length, pos = decodeVarUInt(self._data, pos, self._end)
	end
	if length > maximum then error(message, 3) end
	ensureReadable(self, pos, length)
	return length, pos
end

local function destination(target: buffer, offset: number?): (number, number)
	local capacity = buffer.len(target)
	if offset == nil then return 0, capacity end
	checkInteger(offset, 0, capacity)
	return offset, capacity - offset
end

local function setWindow(self: ReaderState, data: buffer, offset: number, length: number)
	self._data = data
	self._start = offset
	self._pos = offset
	self._end = offset + length
end

function Writer.size(self: WriterState): number
	return self._pos
end

function Writer.capacity(self: WriterState): number
	return self._capacity
end

function Writer.reset(self: WriterState)
	self._pos = 0
end

function Writer.clear(self: WriterState)
	self._pos = 0
	self._fixed = nil
	self._capacity = 0
	self._data = EMPTY
end

function Writer.truncate(self: WriterState, size: number)
	checkInteger(size, 0, self._pos)
	self._pos = size
end

function Writer.writeZeros(self: WriterState, count: number)
	checkInteger(count, 0, self._limit - self._pos)
	local pos = ensureCapacity(self, count)
	if count > 0 then buffer.fill(self._data, pos, 0, count) end
	self._pos = pos + count
end

function Writer.writeAt(self: WriterState, offset: number, data: buffer)
	local length = buffer.len(data)
	checkInteger(offset, 0, self._pos - length)
	if length > 0 then buffer.copy(self._data, offset, data) end
end

function Writer.finish(self: WriterState): buffer
	local result = buffer.create(self._pos)
	if self._pos > 0 then buffer.copy(result, 0, self._data, 0, self._pos) end
	return result
end

function Writer.finishInto(self: WriterState, target: buffer, offset: number?): number
	local start, available = destination(target, offset)
	if self._pos > available then error("FastBuffer: destination too small", 2) end
	if self._pos > 0 then buffer.copy(target, start, self._data, 0, self._pos) end
	return self._pos
end

function Writer.reserve(self: WriterState, count: number)
	checkInteger(count, 0, self._limit - self._pos)
	ensureCapacity(self, count)
end

function Writer.trim(self: WriterState, minimumCapacity: number?)
	local minimum = if minimumCapacity == nil then 0 else minimumCapacity
	checkInteger(minimum, 0, self._limit)
	local capacity = if minimum > self._pos then minimum else self._pos
	if self._fixed or capacity >= self._capacity then return end
	resize(self, capacity)
end

function Reader.position(self: ReaderState): number
	return self._pos - self._start
end

function Reader.remaining(self: ReaderState): number
	return self._end - self._pos
end

function Reader.seek(self: ReaderState, position: number)
	checkInteger(position, 0, self._end - self._start)
	self._pos = self._start + position
end

function Reader.skip(self: ReaderState, count: number)
	checkInteger(count, 0, self._end - self._pos)
	self._pos += count
end

function Reader.reset(self: ReaderState, data: buffer?)
	if data ~= nil then
		local length = buffer.len(data)
		if length > self._limit then error("FastBuffer: input limit exceeded", 2) end
		setWindow(self, data, 0, length)
	else
		self._pos = self._start
	end
end

function Reader.resetRange(self: ReaderState, data: buffer, offset: number, length: number)
	local capacity = buffer.len(data)
	checkInteger(offset, 0, capacity)
	checkInteger(length, 0, capacity - offset)
	if length > self._limit then error("FastBuffer: input limit exceeded", 2) end
	setWindow(self, data, offset, length)
end

function Reader.resetWriter(self: ReaderState, writer: WriterState)
	local length = writer._pos
	local data = writer._data
	checkInteger(length, 0, buffer.len(data))
	if length > self._limit then error("FastBuffer: input limit exceeded", 2) end
	setWindow(self, data, 0, length)
end

function Reader.clear(self: ReaderState)
	setWindow(self, EMPTY, 0, 0)
end

function Writer.writeUInt8(self: WriterState, value: number)
	checkInteger(value, 0, 255)
	local pos = ensureCapacity(self, 1)
	buffer.writeu8(self._data, pos, value)
	self._pos = pos + 1
end

function Reader.readUInt8(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 1)
	local value = buffer.readu8(self._data, pos)
	self._pos = pos + 1
	return value
end

function Writer.writeUInt16(self: WriterState, value: number)
	checkInteger(value, 0, 65535)
	local pos = ensureCapacity(self, 2)
	buffer.writeu16(self._data, pos, value)
	self._pos = pos + 2
end

function Reader.readUInt16(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 2)
	local value = buffer.readu16(self._data, pos)
	self._pos = pos + 2
	return value
end

function Writer.writeUInt24(self: WriterState, value: number)
	checkInteger(value, 0, 16777215)
	local pos = ensureCapacity(self, 3)
	buffer.writeu16(self._data, pos, value)
	buffer.writeu8(self._data, pos + 2, bit32.rshift(value, 16))
	self._pos = pos + 3
end

function Reader.readUInt24(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 3)
	local value = buffer.readu16(self._data, pos) + buffer.readu8(self._data, pos + 2) * 65536
	self._pos = pos + 3
	return value
end

function Writer.writeUInt32(self: WriterState, value: number)
	if type(value) ~= "number" or not (value >= 0 and value <= MAX_U32 and value == math.floor(value)) then
		error("FastBuffer: integer out of range", 2)
	end
	local pos = self._pos
	local finish = pos + 4
	if finish > self._capacity then grow(self, finish) end
	buffer.writeu32(self._data, pos, value)
	self._pos = finish
end

function Reader.readUInt32(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 4)
	local value = buffer.readu32(self._data, pos)
	self._pos = pos + 4
	return value
end

function Writer.writeInt8(self: WriterState, value: number)
	checkInteger(value, -128, 127)
	local pos = ensureCapacity(self, 1)
	buffer.writei8(self._data, pos, value)
	self._pos = pos + 1
end

function Reader.readInt8(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 1)
	local value = buffer.readi8(self._data, pos)
	self._pos = pos + 1
	return value
end

function Writer.writeInt16(self: WriterState, value: number)
	checkInteger(value, -32768, 32767)
	local pos = ensureCapacity(self, 2)
	buffer.writei16(self._data, pos, value)
	self._pos = pos + 2
end

function Reader.readInt16(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 2)
	local value = buffer.readi16(self._data, pos)
	self._pos = pos + 2
	return value
end

function Writer.writeInt24(self: WriterState, value: number)
	checkInteger(value, -8388608, 8388607)
	local pos = ensureCapacity(self, 3)
	buffer.writeu16(self._data, pos, value)
	buffer.writeu8(self._data, pos + 2, bit32.rshift(value, 16))
	self._pos = pos + 3
end

function Reader.readInt24(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 3)
	local value = buffer.readu16(self._data, pos) + buffer.readu8(self._data, pos + 2) * 65536
	self._pos = pos + 3
	return if value >= 8388608 then value - 16777216 else value
end

function Writer.writeInt32(self: WriterState, value: number)
	checkInteger(value, MIN_I32, MAX_I32)
	local pos = ensureCapacity(self, 4)
	buffer.writei32(self._data, pos, value)
	self._pos = pos + 4
end

function Reader.readInt32(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 4)
	local value = buffer.readi32(self._data, pos)
	self._pos = pos + 4
	return value
end

-- Convert binary64 directly to binary16 to avoid double rounding through Float32.
local function roundEven(value: number): number
	local whole = math.floor(value)
	local fraction = value - whole
	if fraction > 0.5 or (fraction == 0.5 and whole % 2 == 1) then return whole + 1 end
	return whole
end

local function toHalf(value: number): number
	if type(value) ~= "number" then error("FastBuffer: expected number", 3) end
	if value ~= value then return 0x7E00 end
	local sign = if value < 0 or (value == 0 and 1 / value < 0) then 0x8000 else 0
	local magnitude = math.abs(value)
	if magnitude >= 65520 then return sign + 0x7C00 end
	if magnitude < 2 ^ -14 then return sign + roundEven(magnitude * 16777216) end
	local fraction, exponent = math.frexp(magnitude)
	return sign + (exponent + 13) * 1024 + roundEven(fraction * 2048)
end

local function fromHalf(bits: number): number
	local sign = if bits >= 32768 then -1 else 1
	local exponent = bit32.extract(bits, 10, 5)
	local fraction = bit32.band(bits, 1023)
	if exponent == 0 then return sign * (fraction / 16777216) end
	if exponent == 31 then return if fraction == 0 then sign * math.huge else 0 / 0 end
	return sign * math.ldexp(1024 + fraction, exponent - 25)
end

function Writer.writeFloat16(self: WriterState, value: number)
	local bits = toHalf(value)
	local pos = ensureCapacity(self, 2)
	buffer.writeu16(self._data, pos, bits)
	self._pos = pos + 2
end

function Reader.readFloat16(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 2)
	local value = fromHalf(buffer.readu16(self._data, pos))
	self._pos = pos + 2
	return value
end

function Writer.writeFloat32(self: WriterState, value: number)
	if type(value) ~= "number" then error("FastBuffer: expected number", 2) end
	local pos = ensureCapacity(self, 4)
	buffer.writef32(self._data, pos, value)
	self._pos = pos + 4
end

function Reader.readFloat32(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 4)
	local value = buffer.readf32(self._data, pos)
	self._pos = pos + 4
	return value
end

function Writer.writeFloat64(self: WriterState, value: number)
	if type(value) ~= "number" then error("FastBuffer: expected number", 2) end
	local pos = ensureCapacity(self, 8)
	buffer.writef64(self._data, pos, value)
	self._pos = pos + 8
end

function Reader.readFloat64(self: ReaderState): number
	local pos = self._pos
	ensureReadable(self, pos, 8)
	local value = buffer.readf64(self._data, pos)
	self._pos = pos + 8
	return value
end

function Writer.writeBool(self: WriterState, value: boolean)
	if type(value) ~= "boolean" then error("FastBuffer: expected boolean", 2) end
	local pos = ensureCapacity(self, 1)
	buffer.writeu8(self._data, pos, if value then 1 else 0)
	self._pos = pos + 1
end

function Reader.readBool(self: ReaderState): boolean
	local pos = self._pos
	ensureReadable(self, pos, 1)
	local value = buffer.readu8(self._data, pos)
	if value > 1 then error("FastBuffer: invalid boolean", 2) end
	self._pos = pos + 1
	return value == 1
end

-- Offsets are absolute within the logical packet. Bit operations never move the byte cursor.
local function checkBits(bytes: number, offset: number, width: number)
	checkInteger(width, 1, 32)
	checkInteger(offset, 0, bytes * 8 - width)
end

function Writer.writeBits(self: WriterState, offset: number, width: number, value: number)
	checkBits(self._pos, offset, width)
	checkInteger(value, 0, 2 ^ width - 1)
	buffer.writebits(self._data, offset, width, value)
end

function Reader.readBits(self: ReaderState, offset: number, width: number): number
	checkBits(self._end - self._start, offset, width)
	return buffer.readbits(self._data, self._start * 8 + offset, width)
end

function Writer.writeFlags(self: WriterState, a: boolean, b: boolean, c: boolean, d: boolean, e: boolean, f: boolean, g: boolean, h: boolean)
	if type(a) ~= "boolean" or type(b) ~= "boolean" or type(c) ~= "boolean" or type(d) ~= "boolean" or type(e) ~= "boolean" or type(f) ~= "boolean" or type(g) ~= "boolean" or type(h) ~= "boolean" then
		error("FastBuffer: expected eight booleans", 2)
	end
	local low = (a and 1 or 0) + (b and 2 or 0) + (c and 4 or 0) + (d and 8 or 0)
	local high = (e and 16 or 0) + (f and 32 or 0) + (g and 64 or 0) + (h and 128 or 0)
	local pos = ensureCapacity(self, 1)
	buffer.writeu8(self._data, pos, low + high)
	self._pos = pos + 1
end

function Reader.readFlags(self: ReaderState): (boolean, boolean, boolean, boolean, boolean, boolean, boolean, boolean)
	local flags = Reader.readUInt8(self)
	return bit32.btest(flags, 1), bit32.btest(flags, 2), bit32.btest(flags, 4), bit32.btest(flags, 8), bit32.btest(flags, 16), bit32.btest(flags, 32), bit32.btest(flags, 64), bit32.btest(flags, 128)
end

function Writer.writeVarUInt(self: WriterState, value: number)
	checkInteger(value, 0, MAX_U32)
	writeEncoded(self, value)
end

function Reader.readVarUInt(self: ReaderState): number
	local value, pos = decodeVarUInt(self._data, self._pos, self._end)
	self._pos = pos
	return value
end

function Writer.writeVarInt(self: WriterState, value: number)
	checkInteger(value, MIN_I32, MAX_I32)
	local encoded = if value < 0 then -value * 2 - 1 else value * 2
	writeEncoded(self, encoded)
end

function Reader.readVarInt(self: ReaderState): number
	local value, pos = decodeVarUInt(self._data, self._pos, self._end)
	self._pos = pos
	local magnitude = bit32.rshift(value, 1)
	return if value % 2 == 0 then magnitude else -magnitude - 1
end

function Writer.writeString(self: WriterState, value: string)
	if type(value) ~= "string" then error("FastBuffer: expected string", 2) end
	local length = #value
	local pos = writePrefix(self, length)
	if length > 0 then buffer.writestring(self._data, pos, value) end
	self._pos = pos + length
end

function Reader.readString(self: ReaderState, maxBytes: number?): string
	local pos = self._pos
	if pos < self._end then
		local short = buffer.readu8(self._data, pos)
		if short < 128 and short < self._end - pos then
			if maxBytes ~= nil then checkInteger(maxBytes, short, self._limit) end
			local value = buffer.readstring(self._data, pos + 1, short)
			self._pos = pos + 1 + short
			return value
		end
	end
	local length: number
	length, pos = readPrefix(self, maxBytes, "FastBuffer: string limit exceeded")
	local value = if length == 0 then "" else buffer.readstring(self._data, pos, length)
	self._pos = pos + length
	return value
end

function Writer.writeBuffer(self: WriterState, value: buffer)
	local length = buffer.len(value)
	local pos = writePrefix(self, length)
	if length > 0 then buffer.copy(self._data, pos, value) end
	self._pos = pos + length
end

function Reader.readBuffer(self: ReaderState, maxBytes: number?): buffer
	local length, pos = readPrefix(self, maxBytes, "FastBuffer: buffer limit exceeded")
	local value = buffer.create(length)
	if length > 0 then buffer.copy(value, 0, self._data, pos, length) end
	self._pos = pos + length
	return value
end

function Writer.writeRaw(self: WriterState, value: buffer, offset: number?, count: number?)
	local capacity = buffer.len(value)
	local start = 0
	if offset ~= nil then
		checkInteger(offset, 0, capacity)
		start = offset
	end
	local length = capacity - start
	if count ~= nil then
		checkInteger(count, 0, length)
		length = count
	end
	local pos = ensureCapacity(self, length)
	if length > 0 then buffer.copy(self._data, pos, value, start, length) end
	self._pos = pos + length
end

function Reader.readRawInto(self: ReaderState, target: buffer, count: number, offset: number?): number
	local start, available = destination(target, offset)
	checkInteger(count, 0, available)
	local pos = self._pos
	ensureReadable(self, pos, count)
	if count > 0 then buffer.copy(target, start, self._data, pos, count) end
	self._pos = pos + count
	return count
end

function Reader.readBufferInto(self: ReaderState, target: buffer, offset: number?, maxBytes: number?): number
	if offset == nil and maxBytes == nil and self._pos < self._end then
		local pos = self._pos
		local length = buffer.readu8(self._data, pos)
		if length < 128 and length < self._end - pos and length <= buffer.len(target) then
			if length > 0 then buffer.copy(target, 0, self._data, pos + 1, length) end
			self._pos = pos + 1 + length
			return length
		end
	end
	local start, available = destination(target, offset)
	local length, pos = readPrefix(self, maxBytes, "FastBuffer: buffer limit exceeded")
	if length > available then error("FastBuffer: destination too small", 2) end
	if length > 0 then buffer.copy(target, start, self._data, pos, length) end
	self._pos = pos + length
	return length
end

-- Arrays are dense, unprefixed and validated in full before touching output.
local function arraySize(values: {number}, maximum: number, low: number?, high: number?): number
	if type(values) ~= "table" or getmetatable(values) ~= nil then error("FastBuffer: expected plain array", 3) end
	local count = #values
	if count > maximum then error("FastBuffer: array exceeds write limit", 3) end
	local seen = 0
	for key, value in values do
		checkInteger(key, 1, count)
		if low ~= nil and high ~= nil then
			checkInteger(value, low, high)
		elseif type(value) ~= "number" then
			error("FastBuffer: expected numeric array", 3)
		end
		seen += 1
	end
	if seen ~= count then error("FastBuffer: sparse array", 3) end
	return count
end

local function arrayTarget(count: number, reuse: {number}?): {number}
	if reuse == nil then return table.create(count) :: {number} end
	if type(reuse) ~= "table" or getmetatable(reuse) ~= nil then error("FastBuffer: expected plain array", 3) end
	table.clear(reuse)
	return reuse
end

function Writer.writeUInt8Array(self: WriterState, values: {number})
	local count = arraySize(values, (self._limit - self._pos) / 1, 0, 255)
	local pos = ensureCapacity(self, count * 1)
	local data = self._data
	for i = 1, count do
		buffer.writeu8(data, pos, values[i])
		pos += 1
	end
	self._pos = pos
end

function Reader.readUInt8Array(self: ReaderState, count: number, reuse: {number}?): {number}
	local pos = self._pos
	checkInteger(count, 0, (self._end - pos) / 1)
	local values = arrayTarget(count, reuse)
	local data = self._data
	for i = 1, count do
		values[i] = buffer.readu8(data, pos)
		pos += 1
	end
	self._pos = pos
	return values
end

function Writer.writeUInt16Array(self: WriterState, values: {number})
	local count = arraySize(values, (self._limit - self._pos) / 2, 0, 65535)
	local pos = ensureCapacity(self, count * 2)
	local data = self._data
	for i = 1, count do
		buffer.writeu16(data, pos, values[i])
		pos += 2
	end
	self._pos = pos
end

function Reader.readUInt16Array(self: ReaderState, count: number, reuse: {number}?): {number}
	local pos = self._pos
	checkInteger(count, 0, (self._end - pos) / 2)
	local values = arrayTarget(count, reuse)
	local data = self._data
	for i = 1, count do
		values[i] = buffer.readu16(data, pos)
		pos += 2
	end
	self._pos = pos
	return values
end

function Writer.writeUInt32Array(self: WriterState, values: {number})
	local count = arraySize(values, (self._limit - self._pos) / 4, 0, MAX_U32)
	local pos = ensureCapacity(self, count * 4)
	local data = self._data
	for i = 1, count do
		buffer.writeu32(data, pos, values[i])
		pos += 4
	end
	self._pos = pos
end

function Reader.readUInt32Array(self: ReaderState, count: number, reuse: {number}?): {number}
	local pos = self._pos
	checkInteger(count, 0, (self._end - pos) / 4)
	local values = arrayTarget(count, reuse)
	local data = self._data
	for i = 1, count do
		values[i] = buffer.readu32(data, pos)
		pos += 4
	end
	self._pos = pos
	return values
end

function Writer.writeInt16Array(self: WriterState, values: {number})
	local count = arraySize(values, (self._limit - self._pos) / 2, -32768, 32767)
	local pos = ensureCapacity(self, count * 2)
	local data = self._data
	for i = 1, count do
		buffer.writei16(data, pos, values[i])
		pos += 2
	end
	self._pos = pos
end

function Reader.readInt16Array(self: ReaderState, count: number, reuse: {number}?): {number}
	local pos = self._pos
	checkInteger(count, 0, (self._end - pos) / 2)
	local values = arrayTarget(count, reuse)
	local data = self._data
	for i = 1, count do
		values[i] = buffer.readi16(data, pos)
		pos += 2
	end
	self._pos = pos
	return values
end

function Writer.writeInt32Array(self: WriterState, values: {number})
	local count = arraySize(values, (self._limit - self._pos) / 4, MIN_I32, MAX_I32)
	local pos = ensureCapacity(self, count * 4)
	local data = self._data
	for i = 1, count do
		buffer.writei32(data, pos, values[i])
		pos += 4
	end
	self._pos = pos
end

function Reader.readInt32Array(self: ReaderState, count: number, reuse: {number}?): {number}
	local pos = self._pos
	checkInteger(count, 0, (self._end - pos) / 4)
	local values = arrayTarget(count, reuse)
	local data = self._data
	for i = 1, count do
		values[i] = buffer.readi32(data, pos)
		pos += 4
	end
	self._pos = pos
	return values
end

function Writer.writeFloat32Array(self: WriterState, values: {number})
	local count = arraySize(values, (self._limit - self._pos) / 4, nil, nil)
	local pos = ensureCapacity(self, count * 4)
	local data = self._data
	for i = 1, count do
		buffer.writef32(data, pos, values[i])
		pos += 4
	end
	self._pos = pos
end

function Reader.readFloat32Array(self: ReaderState, count: number, reuse: {number}?): {number}
	local pos = self._pos
	checkInteger(count, 0, (self._end - pos) / 4)
	local values = arrayTarget(count, reuse)
	local data = self._data
	for i = 1, count do
		values[i] = buffer.readf32(data, pos)
		pos += 4
	end
	self._pos = pos
	return values
end

-- Spatial fields use little-endian Float32 unless a compact format is requested.
local function finite32(value: number): number
	if not (math.abs(value) <= 3.4028234663852886e38) then error("FastBuffer: invalid spatial component", 3) end
	return value
end

local function positionStep(step: number?): number
	if step == nil then return 0.01 end
	if type(step) ~= "number" or not (step > 0 and step <= 1e34) then error("FastBuffer: invalid position step", 3) end
	return step
end

local function coordinate(value: number, step: number): number
	local n = math.round(value / step)
	checkInteger(n, -32768, 32767)
	return n
end

function Writer.writeVector2(self: WriterState, value: Vector2)
	if typeof(value) ~= "Vector2" then error("FastBuffer: expected Vector2", 2) end
	local x, y = finite32(value.X), finite32(value.Y)
	local pos = ensureCapacity(self, 8)
	buffer.writef32(self._data, pos, x)
	buffer.writef32(self._data, pos + 4, y)
	self._pos = pos + 8
end

function Reader.readVector2(self: ReaderState): Vector2
	local pos, data = self._pos, self._data
	ensureReadable(self, pos, 8)
	local value = Vector2.new(finite32(buffer.readf32(data, pos)), finite32(buffer.readf32(data, pos + 4)))
	self._pos = pos + 8
	return value
end

function Writer.writeVector3(self: WriterState, value: Vector3)
	if typeof(value) ~= "Vector3" then error("FastBuffer: expected Vector3", 2) end
	local x, y, z = finite32(value.X), finite32(value.Y), finite32(value.Z)
	local pos = ensureCapacity(self, 12)
	local data = self._data
	buffer.writef32(data, pos, x)
	buffer.writef32(data, pos + 4, y)
	buffer.writef32(data, pos + 8, z)
	self._pos = pos + 12
end

function Reader.readVector3(self: ReaderState): Vector3
	local pos, data = self._pos, self._data
	ensureReadable(self, pos, 12)
	local value = Vector3.new(finite32(buffer.readf32(data, pos)), finite32(buffer.readf32(data, pos + 4)), finite32(buffer.readf32(data, pos + 8)))
	self._pos = pos + 12
	return value
end

local function putPosition(self: WriterState, x: number, y: number, z: number, step: number, size: number): number
	local a, b, c = coordinate(x, step), coordinate(y, step), coordinate(z, step)
	local pos = ensureCapacity(self, size)
	local data = self._data
	buffer.writei16(data, pos, a)
	buffer.writei16(data, pos + 2, b)
	buffer.writei16(data, pos + 4, c)
	return pos + 6
end

local function getPosition(data: buffer, pos: number, step: number): (number, number, number)
	return buffer.readi16(data, pos) * step, buffer.readi16(data, pos + 2) * step, buffer.readi16(data, pos + 4) * step
end

function Writer.writeVector3Quantized(self: WriterState, value: Vector3, step: number?)
	if typeof(value) ~= "Vector3" then error("FastBuffer: expected Vector3", 2) end
	self._pos = putPosition(self, value.X, value.Y, value.Z, positionStep(step), 6)
end

function Reader.readVector3Quantized(self: ReaderState, step: number?): Vector3
	local pos = self._pos
	ensureReadable(self, pos, 6)
	local value = Vector3.new(getPosition(self._data, pos, positionStep(step)))
	self._pos = pos + 6
	return value
end

local function channel(v: number): number
	if not (v >= 0 and v <= 1) then error("FastBuffer: color outside [0,1]", 3) end
	return math.round(v * 255)
end

function Writer.writeColor3(self: WriterState, value: Color3)
	if typeof(value) ~= "Color3" then error("FastBuffer: expected Color3", 2) end
	local red, green, blue = channel(value.R), channel(value.G), channel(value.B)
	local pos = ensureCapacity(self, 3)
	buffer.writeu8(self._data, pos, red)
	buffer.writeu8(self._data, pos + 1, green)
	buffer.writeu8(self._data, pos + 2, blue)
	self._pos = pos + 3
end

function Reader.readColor3(self: ReaderState): Color3
	local pos, data = self._pos, self._data
	ensureReadable(self, pos, 3)
	local value = Color3.fromRGB(buffer.readu8(data, pos), buffer.readu8(data, pos + 1), buffer.readu8(data, pos + 2))
	self._pos = pos + 3
	return value
end

function Writer.writeUDim2(self: WriterState, value: UDim2)
	if typeof(value) ~= "UDim2" then error("FastBuffer: expected UDim2", 2) end
	local x, y = value.X, value.Y
	local sx, sy = finite32(x.Scale), finite32(y.Scale)
	local pos = ensureCapacity(self, 16)
	local data = self._data
	buffer.writef32(data, pos, sx)
	buffer.writei32(data, pos + 4, x.Offset)
	buffer.writef32(data, pos + 8, sy)
	buffer.writei32(data, pos + 12, y.Offset)
	self._pos = pos + 16
end

function Reader.readUDim2(self: ReaderState): UDim2
	local pos, data = self._pos, self._data
	ensureReadable(self, pos, 16)
	local value = UDim2.new(finite32(buffer.readf32(data, pos)), buffer.readi32(data, pos + 4), finite32(buffer.readf32(data, pos + 8)), buffer.readi32(data, pos + 12))
	self._pos = pos + 16
	return value
end

-- Smallest three. Store a two-bit index and three signed 15-bit components.
local ROT_SCALE = 16383 * math.sqrt(2)

local function packRotation(x: number, y: number, z: number, w: number): (number, number, number)
	if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" or type(w) ~= "number" then error("FastBuffer: expected quaternion", 3) end
	local peak = math.max(math.abs(x), math.abs(y), math.abs(z), math.abs(w))
	if not (peak > 0 and peak < math.huge) then error("FastBuffer: invalid quaternion", 3) end
	x, y, z, w = x / peak, y / peak, z / peak, w / peak
	local norm = math.sqrt(x*x + y*y + z*z + w*w)
	if not (norm > 0 and norm < math.huge) then error("FastBuffer: invalid quaternion", 3) end
	local index, largest, a, b, c = 0, x, y, z, w
	if math.abs(y) > math.abs(largest) then index, largest, a, b, c = 1, y, x, z, w end
	if math.abs(z) > math.abs(largest) then index, largest, a, b, c = 2, z, x, y, w end
	if math.abs(w) > math.abs(largest) then index, largest, a, b, c = 3, w, x, y, z end
	local scale = if largest < 0 then -ROT_SCALE else ROT_SCALE
	local u = math.round(a / norm * scale) + 16383
	local v = math.round(b / norm * scale) + 16383
	local t = math.round(c / norm * scale) + 16383
	return u * 2 + index % 2, v * 2 + math.floor(index / 2), t
end

local function putRotation(data: buffer, pos: number, a: number, b: number, c: number)
	buffer.writeu16(data, pos, a)
	buffer.writeu16(data, pos + 2, b)
	buffer.writeu16(data, pos + 4, c)
end

local function getRotation(data: buffer, pos: number): (number, number, number, number)
	local u, v, t = buffer.readu16(data, pos), buffer.readu16(data, pos + 2), buffer.readu16(data, pos + 4)
	if u >= 65534 or v >= 65534 or t >= 32767 then error("FastBuffer: reserved rotation code", 3) end
	local index = u % 2 + 2 * (v % 2)
	local a = (math.floor(u / 2) - 16383) / ROT_SCALE
	local b = (math.floor(v / 2) - 16383) / ROT_SCALE
	local c = (t - 16383) / ROT_SCALE
	local square = 1 - a*a - b*b - c*c
	if square < 0.2499 or square + 0.0002 < math.max(a*a, b*b, c*c) then error("FastBuffer: invalid rotation", 3) end
	local d = math.sqrt(square)
	if index == 0 then return d, a, b, c end
	if index == 1 then return a, d, b, c end
	if index == 2 then return a, b, d, c end
	return a, b, c, d
end

function Writer.writeQuaternion(self: WriterState, x: number, y: number, z: number, w: number)
	local a, b, c = packRotation(x, y, z, w)
	local pos = ensureCapacity(self, 6)
	putRotation(self._data, pos, a, b, c)
	self._pos = pos + 6
end

function Reader.readQuaternion(self: ReaderState): (number, number, number, number)
	local pos = self._pos
	ensureReadable(self, pos, 6)
	local x, y, z, w = getRotation(self._data, pos)
	self._pos = pos + 6
	return x, y, z, w
end

local function identityBasis(a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number): boolean
	return a == 1 and e == 1 and i == 1 and b == 0 and c == 0 and d == 0 and f == 0 and g == 0 and h == 0
end

local function checkBasis(a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number)
	local rowError = math.max(math.abs(a*a+b*b+c*c-1), math.abs(d*d+e*e+f*f-1), math.abs(a*d+b*e+c*f))
	local crossError = math.max(math.abs(b*f-c*e-g), math.abs(c*d-a*f-h), math.abs(a*e-b*d-i))
	if not (rowError <= 0.001 and crossError <= 0.001 and math.abs(a+b+c+d+e+f+g+h+i) < math.huge) then error("FastBuffer: invalid CFrame basis", 3) end
end

local function matrixRotation(a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number): (number, number, number)
	-- Each branch returns a quaternion scaled by four times its dominant component.
	if a+e+i > 0 then return packRotation(h-f, c-g, d-b, 1+a+e+i) end
	if a >= e and a >= i then return packRotation(1+a-e-i, b+d, c+g, h-f) end
	if e >= i then return packRotation(b+d, 1+e-a-i, f+h, c-g) end
	return packRotation(c+g, f+h, 1+i-a-e, d-b)
end

function Writer.writeCFrameCompressed(self: WriterState, value: CFrame, step: number?)
	if typeof(value) ~= "CFrame" then error("FastBuffer: expected CFrame", 2) end
	local x,y,z,a,b,c,d,e,f,g,h,i = value:GetComponents()
	local u,v,t = 32767,32767,16383
	if not identityBasis(a,b,c,d,e,f,g,h,i) then
		checkBasis(a,b,c,d,e,f,g,h,i)
		u,v,t = matrixRotation(a,b,c,d,e,f,g,h,i)
	end
	local pos = putPosition(self, x,y,z, positionStep(step), 12)
	putRotation(self._data, pos, u,v,t)
	self._pos = pos + 6
end

function Reader.readCFrameCompressed(self: ReaderState, step: number?): CFrame
	local pos, data = self._pos, self._data
	ensureReadable(self, pos, 12)
	local x,y,z = getPosition(data, pos, positionStep(step))
	if buffer.readu32(data, pos + 6) == 0x7FFF7FFF and buffer.readu16(data, pos + 10) == 16383 then
		local translation = CFrame.new(x,y,z)
		self._pos = pos + 12
		return translation
	end
	local qx,qy,qz,qw = getRotation(data, pos + 6)
	local value = CFrame.new(x,y,z,qx,qy,qz,qw)
	self._pos = pos + 12
	return value
end

function Writer.writeCFrame(self: WriterState, value: CFrame)
	if typeof(value) ~= "CFrame" then error("FastBuffer: expected CFrame", 2) end
	local x,y,z,a,b,c,d,e,f,g,h,i = value:GetComponents()
	finite32(x)
	finite32(y)
	finite32(z)
	checkBasis(a,b,c,d,e,f,g,h,i)
	local pos = ensureCapacity(self, 48)
	local data = self._data
	buffer.writef32(data, pos + 0, x)
	buffer.writef32(data, pos + 4, y)
	buffer.writef32(data, pos + 8, z)
	buffer.writef32(data, pos + 12, a)
	buffer.writef32(data, pos + 16, b)
	buffer.writef32(data, pos + 20, c)
	buffer.writef32(data, pos + 24, d)
	buffer.writef32(data, pos + 28, e)
	buffer.writef32(data, pos + 32, f)
	buffer.writef32(data, pos + 36, g)
	buffer.writef32(data, pos + 40, h)
	buffer.writef32(data, pos + 44, i)
	self._pos = pos + 48
end

function Reader.readCFrame(self: ReaderState): CFrame
	local pos, data = self._pos, self._data
	ensureReadable(self, pos, 48)
	local x = finite32(buffer.readf32(data, pos + 0))
	local y = finite32(buffer.readf32(data, pos + 4))
	local z = finite32(buffer.readf32(data, pos + 8))
	local a = finite32(buffer.readf32(data, pos + 12))
	local b = finite32(buffer.readf32(data, pos + 16))
	local c = finite32(buffer.readf32(data, pos + 20))
	local d = finite32(buffer.readf32(data, pos + 24))
	local e = finite32(buffer.readf32(data, pos + 28))
	local f = finite32(buffer.readf32(data, pos + 32))
	local g = finite32(buffer.readf32(data, pos + 36))
	local h = finite32(buffer.readf32(data, pos + 40))
	local i = finite32(buffer.readf32(data, pos + 44))
	checkBasis(a,b,c,d,e,f,g,h,i)
	local value = CFrame.new(x,y,z,a,b,c,d,e,f,g,h,i)
	self._pos = pos + 48
	return value
end

function Writer.tryWriteUInt32(self: WriterState, value: number): (boolean, string?)
	local ok, message = pcall(Writer.writeUInt32, self, value)
	if ok then return true, nil end
	return false, tostring(message)
end

function Reader.tryReadUInt32(self: ReaderState): (number?, string?)
	local ok, value = pcall(Reader.readUInt32, self)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Writer.tryWriteVarUInt(self: WriterState, value: number): (boolean, string?)
	local ok, message = pcall(Writer.writeVarUInt, self, value)
	if ok then return true, nil end
	return false, tostring(message)
end

function Reader.tryReadVarUInt(self: ReaderState): (number?, string?)
	local ok, value = pcall(Reader.readVarUInt, self)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Writer.tryWriteVarInt(self: WriterState, value: number): (boolean, string?)
	local ok, message = pcall(Writer.writeVarInt, self, value)
	if ok then return true, nil end
	return false, tostring(message)
end

function Reader.tryReadVarInt(self: ReaderState): (number?, string?)
	local ok, value = pcall(Reader.readVarInt, self)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Writer.tryWriteBool(self: WriterState, value: boolean): (boolean, string?)
	local ok, message = pcall(Writer.writeBool, self, value)
	if ok then return true, nil end
	return false, tostring(message)
end

function Reader.tryReadBool(self: ReaderState): (boolean?, string?)
	local ok, value = pcall(Reader.readBool, self)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Writer.tryWriteString(self: WriterState, value: string): (boolean, string?)
	local ok, message = pcall(Writer.writeString, self, value)
	if ok then return true, nil end
	return false, tostring(message)
end

function Reader.tryReadString(self: ReaderState, maxBytes: number?): (string?, string?)
	local ok, value = pcall(Reader.readString, self, maxBytes)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Writer.tryWriteBuffer(self: WriterState, value: buffer): (boolean, string?)
	local ok, message = pcall(Writer.writeBuffer, self, value)
	if ok then return true, nil end
	return false, tostring(message)
end

function Reader.tryReadBuffer(self: ReaderState, maxBytes: number?): (buffer?, string?)
	local ok, value = pcall(Reader.readBuffer, self, maxBytes)
	if ok then return value, nil end
	return nil, tostring(value)
end

export type Writer = typeof(setmetatable({} :: WriterState, Writer))
export type Reader = typeof(setmetatable({} :: ReaderState, Reader))

function FastBuffer.writer(initialCapacity: number?, maxBytes: number?): Writer
	local limit = if maxBytes == nil then DEFAULT_LIMIT else maxBytes
	checkInteger(limit, 0, MAX_CAPACITY)
	local capacity = if initialCapacity ~= nil then initialCapacity elseif limit < DEFAULT_CAPACITY then limit else DEFAULT_CAPACITY
	checkInteger(capacity, 0, limit)
	local state: WriterState = { _data = if capacity == 0 then EMPTY else buffer.create(capacity), _pos = 0, _capacity = capacity, _limit = limit }
	return setmetatable(state, Writer)
end

function FastBuffer.reader(data: buffer, maxBytes: number?): Reader
	local limit = if maxBytes == nil then DEFAULT_LIMIT else maxBytes
	checkInteger(limit, 0, MAX_CAPACITY)
	local length = buffer.len(data)
	if length > limit then error("FastBuffer: input limit exceeded", 2) end
	local state: ReaderState = { _data = data, _pos = 0, _start = 0, _end = length, _limit = limit }
	return setmetatable(state, Reader)
end

function FastBuffer.varUIntSize(value: number): number
	checkInteger(value, 0, MAX_U32)
	return varUIntSize(value)
end

function FastBuffer.writerInto(target: buffer, maxBytes: number?): Writer
	local length = buffer.len(target)
	local limit = if maxBytes == nil then length else maxBytes
	checkInteger(limit, 0, length)
	local state: WriterState = { _data = target, _pos = 0, _capacity = limit, _limit = limit, _fixed = true }
	return setmetatable(state, Writer)
end

local BitWriter = {}
local BitReader = {}
BitWriter.__index = BitWriter
BitReader.__index = BitReader

type BitOutput = { _writer: WriterState, _bits: number }
type BitInput = { _data: buffer, _bits: number, _end: number }

local function appendBits(self: BitOutput, value: number, width: number)
	local writer = self._writer
	local offset = self._bits
	local nextBit = offset + width
	local bytes = math.ceil(nextBit / 8)
	if bytes > writer._capacity then grow(writer, bytes) end
	-- Clear only unused high bits. Previously written bits in a shared byte survive.
	local tail = nextBit % 8
	if tail ~= 0 and bytes > writer._pos then buffer.writeu8(writer._data, bytes - 1, 0) end
	buffer.writebits(writer._data, offset, width, value)
	writer._pos = bytes
	self._bits = nextBit
end

local function takeBits(self: BitInput, width: number): number
	local offset = self._bits
	if width > self._end - offset then error("FastBuffer: truncated bit field", 3) end
	local value = buffer.readbits(self._data, offset, width)
	self._bits = offset + width
	return value
end

local bitLimits: {number} = {}
for width = 1, 32 do bitLimits[width] = 2 ^ width - 1 end
table.freeze(bitLimits)

function BitWriter.writeUInt(self: BitOutput, value: number, width: number)
	local maximum = bitLimits[width]
	if maximum == nil then error("FastBuffer: expected width 1..32", 2) end
	if type(value) ~= "number" or not (value >= 0 and value <= maximum and value == math.floor(value)) then error("FastBuffer: integer out of range", 2) end
	local writer = self._writer
	local offset = self._bits
	local nextBit = offset + width
	local bytes = math.ceil(nextBit / 8)
	if bytes > writer._capacity then grow(writer, bytes) end
	local span = bytes * 8 - offset
	if span <= 32 then
		buffer.writebits(writer._data, offset, span, value)
	else
		buffer.writeu8(writer._data, bytes - 1, 0)
		buffer.writebits(writer._data, offset, width, value)
	end
	writer._pos = bytes
	self._bits = nextBit
end

function BitReader.readUInt(self: BitInput, width: number): number
	if bitLimits[width] == nil then error("FastBuffer: expected width 1..32", 2) end
	return takeBits(self, width)
end

function BitWriter.writeInt(self: BitOutput, value: number, width: number)
	checkInteger(width, 1, 32)
	local bound = 2 ^ (width - 1)
	checkInteger(value, -bound, bound - 1)
	appendBits(self, value, width)
end

function BitReader.readInt(self: BitInput, width: number): number
	checkInteger(width, 1, 32)
	local raw = takeBits(self, width)
	local range = 2 ^ width
	return if raw >= range / 2 then raw - range else raw
end

function BitWriter.writeBool(self: BitOutput, value: boolean)
	if type(value) ~= "boolean" then error("FastBuffer: expected boolean", 2) end
	appendBits(self, if value then 1 else 0, 1)
end

function BitReader.readBool(self: BitInput): boolean
	return takeBits(self, 1) == 1
end

local function checkFixed(width: number, fractionalBits: number)
	checkInteger(width, 1, 32)
	checkInteger(fractionalBits, 0, width - 1)
end

function BitWriter.writeFixed(self: BitOutput, value: number, width: number, fractionalBits: number)
	checkFixed(width, fractionalBits)
	if type(value) ~= "number" then error("FastBuffer: expected number", 2) end
	BitWriter.writeInt(self, math.round(value * 2 ^ fractionalBits), width)
end

function BitReader.readFixed(self: BitInput, width: number, fractionalBits: number): number
	checkFixed(width, fractionalBits)
	return BitReader.readInt(self, width) / 2 ^ fractionalBits
end

local function quantRange(minimum: number, maximum: number, width: number): (number, number)
	checkInteger(width, 1, 32)
	if type(minimum) ~= "number" or type(maximum) ~= "number" or not (minimum < maximum and maximum - minimum < math.huge) then
		error("FastBuffer: invalid quantization range", 3)
	end
	return maximum - minimum, 2 ^ width - 1
end

function BitWriter.writeQuantized(self: BitOutput, value: number, minimum: number, maximum: number, width: number)
	local span, steps = quantRange(minimum, maximum, width)
	if type(value) ~= "number" or not (value >= minimum and value <= maximum) then error("FastBuffer: outside quantization range", 2) end
	appendBits(self, math.round(((value - minimum) / span) * steps), width)
end

function BitReader.readQuantized(self: BitInput, minimum: number, maximum: number, width: number): number
	local span, steps = quantRange(minimum, maximum, width)
	local raw = takeBits(self, width)
	if raw == steps then return maximum end
	return minimum + (raw / steps) * span
end

function BitWriter.align(self: BitOutput)
	self._bits = self._writer._pos * 8
end

function BitReader.align(self: BitInput)
	local padding = (-self._bits) % 8
	if padding > 0 and self._bits < self._end then
		padding = math.min(padding, self._end - self._bits)
		if buffer.readbits(self._data, self._bits, padding) ~= 0 then error("FastBuffer: nonzero padding", 2) end
		self._bits += padding
	end
end

function BitWriter.bitSize(self: BitOutput): number
	return self._bits
end

function BitWriter.size(self: BitOutput): number
	return self._writer._pos
end

function BitWriter.reset(self: BitOutput)
	self._bits = 0
	self._writer._pos = 0
end

function BitWriter.finish(self: BitOutput): buffer
	return Writer.finish(self._writer)
end

function BitWriter.finishInto(self: BitOutput, target: buffer, offset: number?): number
	return Writer.finishInto(self._writer, target, offset)
end

function BitReader.remainingBits(self: BitInput): number
	return self._end - self._bits
end

function BitReader.reset(self: BitInput, data: buffer?, bitLength: number?)
	local source = if data == nil then self._data else data
	local available = buffer.len(source) * 8
	local length = if bitLength ~= nil then bitLength elseif data == nil then self._end else available
	checkInteger(length, 0, available)
	self._data = source
	self._bits = 0
	self._end = length
end

export type BitWriter = typeof(setmetatable({} :: BitOutput, BitWriter))
export type BitReader = typeof(setmetatable({} :: BitInput, BitReader))

local function bitOutput(writer: Writer): BitWriter
	local state: BitOutput = { _writer = writer, _bits = 0 }
	return setmetatable(state, BitWriter)
end

function FastBuffer.bitWriter(initialCapacity: number?, maxBytes: number?): BitWriter
	return bitOutput(FastBuffer.writer(initialCapacity, maxBytes))
end

function FastBuffer.bitWriterInto(target: buffer, maxBytes: number?): BitWriter
	return bitOutput(FastBuffer.writerInto(target, maxBytes))
end

function FastBuffer.bitReader(data: buffer, bitLength: number?): BitReader
	local length = buffer.len(data) * 8
	if bitLength ~= nil then
		checkInteger(bitLength, 0, length)
		length = bitLength
	end
	local state: BitInput = { _data = data, _bits = 0, _end = length }
	return setmetatable(state, BitReader)
end

-- Exact-length storage keeps borrowed packets safe to pass to length-based decoders.
local Pool = {}
Pool.__index = Pool
type PoolState = {
	_budget: number, _count: number, _bytes: number, _live: number, _limit: number,
	_hits: number, _misses: number, _evictions: number, _ticket: number,
	_spare: {buffer}?, _idle: {[number]: {buffer}}, _active: {[buffer]: number}
}
export type Pool = typeof(setmetatable({} :: PoolState, Pool))

local function discardIdle(self: PoolState): boolean
	local size = 0
	for candidate in self._idle do
		if candidate > size then size = candidate end
	end
	if size == 0 then return false end
	local bucket = self._idle[size]
	bucket[#bucket] = nil
	if #bucket == 0 then self._idle[size] = nil; self._spare = bucket end
	self._bytes -= size
	self._count -= 1
	self._evictions += 1
	return true
end

function Pool.acquire(self: PoolState, size: number): (buffer, number)
	checkInteger(size, 1, self._budget)
	if self._ticket >= 9007199254740991 then error("FastBuffer: ticket space exhausted", 2) end
	local bucket = self._idle[size]
	local data: buffer
	if bucket then
		data = bucket[#bucket]
		bucket[#bucket] = nil
		if #bucket == 0 then self._idle[size] = nil; self._spare = bucket end
		self._hits += 1
	else
		while self._bytes + size > self._budget or self._count == self._limit do
			if not discardIdle(self) then error("FastBuffer: pool exhausted", 2) end
		end
		data = buffer.create(size)
		self._count += 1
		self._bytes += size
		self._misses += 1
	end
	self._ticket += 1
	self._active[data] = self._ticket
	self._live += 1
	return data, self._ticket
end

function Pool.release(self: PoolState, data: buffer, ticket: number): boolean
	if ticket == nil or self._active[data] ~= ticket then return false end
	local size = buffer.len(data)
	buffer.fill(data, 0, 0, size)
	self._active[data] = nil
	self._live -= 1
	local bucket = self._idle[size]
	if not bucket then
		bucket = self._spare or {}
		self._spare = nil
		self._idle[size] = bucket
	end
	bucket[#bucket + 1] = data
	return true
end

function Pool.trim(self: PoolState, targetBytes: number): number
	checkInteger(targetBytes, 0, self._budget)
	local before = self._bytes
	while self._bytes > targetBytes and discardIdle(self) do end
	self._spare = nil
	return before - self._bytes
end

function Pool.clear(self: PoolState)
	local idle = 0
	for size, bucket in self._idle do
		idle += #bucket
		self._bytes -= size * #bucket
	end
	self._evictions += idle
	self._count -= idle
	table.clear(self._idle)
	self._spare = nil
end

function Pool.stats(self: PoolState)
	return { bytes = self._bytes, active = self._live, idle = self._count - self._live, hits = self._hits, allocations = self._misses, evictions = self._evictions }
end

function FastBuffer.pool(maxBytes: number?, maxBuffers: number?): Pool
	local budget = if maxBytes == nil then 1048576 else maxBytes
	local count = if maxBuffers == nil then 64 else maxBuffers
	checkInteger(budget, 1, MAX_CAPACITY)
	checkInteger(count, 1, MAX_CAPACITY)
	local state: PoolState = {
		_budget = budget, _limit = count, _count = 0, _bytes = 0, _live = 0,
		_hits = 0, _misses = 0, _evictions = 0, _ticket = 0, _active = {}, _idle = {}
	}
	return setmetatable(state, Pool)
end

table.freeze(Pool)

local hexBytes: {string} = {}

-- Refuse unbounded debug dumps. Payload bytes are included only on request.
function FastBuffer.hex(data: buffer, offset: number?, count: number?): string
	local start, available = destination(data, offset)
	local size = if count == nil then math.min(available, 32) else count
	checkInteger(size, 0, math.min(available, 256))
	local chunks: {string} = table.create(size) :: {string}
	for i = 1, size do
		local byte = buffer.readu8(data, start + i - 1)
		local pair = hexBytes[byte + 1]
		if not pair then
			pair = string.format("%02X", byte)
			hexBytes[byte + 1] = pair
		end
		chunks[i] = pair
	end
	return table.concat(chunks, " ")
end

-- Schema descriptors are immutable and shared. No runtime code generation.
type ArrayPlan = { read measure: (any) -> (number, number, number), read emit: (WriterState, any, number, number, number) -> () }
type Node = { read plan: ArrayPlan?, read size: (any) -> number, read put: (WriterState, any) -> (), read get: (ReaderState) -> any, read depth: number, read cost: number }
export type Field = { read node: Node?, read kind: string, read width: number, read arg: number, read optional: boolean }
export type Record = { [string]: any }
export type SchemaOptions = { headerless: boolean?, maxBytes: number?, deduplicate: boolean? }
type Slot = { read load: number, read flag: boolean, read width: number, read bit: number, read low: number, read high: number, read name: string, read field: Field, read put: any, read get: any }
type Pack = (Layout, buffer, Record) -> number
type Layout = { read rowWord: ((Record) -> number)?, read encodeInto: Pack, read encode: (Layout, Record) -> buffer, read header: number, read rowBits: number, read template: Record, read packedBytes: number, read padding: number, read slots: {Slot}, read names: {[string]: Slot}, read tag: number, read limit: number, read dedup: boolean }
local Types = {}
local Schema = {}
Schema.__index = Schema
local knownFields: {[Field]: boolean} = setmetatable({}, { __mode = "k" }) :: any

local function field(kind: string, width: number, arg: number, optional: boolean, node: Node?): Field
	local item: Field = { node = node, kind = kind, width = width, arg = arg, optional = optional }
	knownFields[item] = true
	table.freeze(item)
	return item
end

Types.Bool = field("Bool", 1, 0, false)
Types.VarUInt = field("VarUInt", 0, 0, false)
Types.VarInt = field("VarInt", 0, 0, false)
Types.Float16 = field("Float16", 0, 2, false)
Types.Float32 = field("Float32", 0, 4, false)
Types.Float64 = field("Float64", 0, 8, false)
Types.Vector2 = field("Vector2", 0, 8, false)
Types.Vector3 = field("Vector3", 0, 12, false)
Types.Color3 = field("Color3", 0, 3, false)
Types.UDim2 = field("UDim2", 0, 16, false)
Types.CFrame = field("CFrame", 0, 48, false)

-- At most 64 immutable integer descriptors and their byte codecs.
local unsignedFields: {Field} = {}
local signedFields: {Field} = {}
local integerNodes: {[Field]: Node} = {}

function Types.UInt(width: number): Field
	checkInteger(width, 1, 32)
	local item = unsignedFields[width]
	if not item then
		item = field("UInt", width, 0, false)
		unsignedFields[width] = item
	end
	return item
end

function Types.Int(width: number): Field
	checkInteger(width, 1, 32)
	local item = signedFields[width]
	if not item then
		item = field("Int", width, 0, false)
		signedFields[width] = item
	end
	return item
end

function Types.String(maxBytes: number?): Field
	local limit = if maxBytes == nil then 65535 else maxBytes
	checkInteger(limit, 0, MAX_CAPACITY)
	return field("String", 0, limit, false)
end

function Types.Vector3Quantized(step: number?, width: number?): Field
	if width ~= nil then checkInteger(width, 16, 16) end
	return field("Vector3Quantized", 0, positionStep(step), false)
end

function Types.CFrameCompressed(step: number?): Field
	return field("CFrameCompressed", 0, positionStep(step), false)
end

function Types.Optional(inner: Field): Field
	if not knownFields[inner] or inner.optional then error("FastBuffer: invalid optional field", 2) end
	return field(inner.kind, inner.width, inner.arg, true, inner.node)
end

local function plain(value: any)
	if type(value) ~= "table" or getmetatable(value) ~= nil then error("FastBuffer: expected plain record", 3) end
end

local function checkRecord(layout: Layout, record: Record)
	plain(record)
	for name in record do
		if not layout.names[name] then error("FastBuffer: unexpected record key", 3) end
	end
end

-- A format fingerprint detects accidental schema mismatches, not malicious edits.
-- Keep only the most recent short name and incoming hash at each position.
-- Weak field references allow a discarded schema and its nested codecs to die.
local hashFields: {Field} = setmetatable({}, {__mode = "v"}) :: any
local hashNames: {string} = {}
local hashInputs: {number} = {}
local hashOutputs: {number} = {}

local function hashField(hash: number, name: string, f: Field, index: number): number
	local cacheable = index <= 32 and #name <= 64
	if cacheable and hashFields[index] == f and hashNames[index] == name and hashInputs[index] == hash then
		return hashOutputs[index]
	end
	local input = hash
	local text = string.format("%d:%s:%s:%d:%.17g:%d;", #name, name, f.kind, f.width, f.arg, if f.optional then 1 else 0)
	for j = 1, #text do
		hash = bit32.bxor(hash, string.byte(text, j))
		hash = (hash * 403 + bit32.lshift(hash, 24)) % 4294967296
	end
	if cacheable then
		hashFields[index], hashNames[index] = f, name
		hashInputs[index], hashOutputs[index] = input, hash
	end
	return hash
end

local function fingerprint(slots: {Slot}, dedup: boolean): number
	local hash = if dedup then 2166136261 else 2166136260
	for i, slot in slots do hash = hashField(hash, slot.name, slot.field, i) end
	return hash
end

export type Schema = typeof(setmetatable({} :: Layout, Schema))

local function valueSize(f: Field, v: any): number
	local kind = f.kind
	if kind == "Bool" then
		if type(v) ~= "boolean" then error("FastBuffer: expected boolean", 3) end
		return 0
	elseif kind == "UInt" then
		checkInteger(v, 0, 2 ^ f.width - 1)
		return 0
	elseif kind == "Int" then
		local half = 2 ^ (f.width - 1)
		checkInteger(v, -half, half - 1)
		return 0
	elseif kind == "VarUInt" then
		checkInteger(v, 0, MAX_U32)
		return varUIntSize(v)
	elseif kind == "VarInt" then
		checkInteger(v, MIN_I32, MAX_I32)
		return varUIntSize(if v < 0 then -2 * v - 1 else 2 * v)
	elseif kind == "String" then
		if type(v) ~= "string" or #v > f.arg then error("FastBuffer: invalid schema string", 3) end
		return #v + varUIntSize(#v)
	elseif kind == "Float16" or kind == "Float32" or kind == "Float64" then
		if type(v) ~= "number" then error("FastBuffer: expected float", 3) end
	elseif kind == "Vector3Quantized" then
		if typeof(v) ~= "Vector3" then error("FastBuffer: expected Vector3", 3) end
		coordinate(v.X, f.arg)
		coordinate(v.Y, f.arg)
		coordinate(v.Z, f.arg)
		return 6
	elseif kind == "CFrameCompressed" then
		if typeof(v) ~= "CFrame" then error("FastBuffer: expected CFrame", 3) end
		local _,_,_,a,b,c,d,e,g,h,i,j = v:GetComponents()
		checkBasis(a,b,c,d,e,g,h,i,j)
		local p = v.Position
		coordinate(p.X, f.arg)
		coordinate(p.Y, f.arg)
		coordinate(p.Z, f.arg)
		return 12
	elseif f.node then return f.node.size(v)
	elseif typeof(v) ~= kind then
		error("FastBuffer: wrong spatial field type", 3)
	elseif kind == "Color3" then
		channel(v.R)
		channel(v.G)
		channel(v.B)
	elseif kind == "Vector2" or kind == "Vector3" then
		finite32(v.X)
		finite32(v.Y)
		if kind == "Vector3" then finite32(v.Z) end
	elseif kind == "UDim2" then
		finite32(v.X.Scale)
		finite32(v.Y.Scale)
	elseif kind == "CFrame" then
		local x,y,z,a,b,c,d,e,g,h,i,j = v:GetComponents()
		finite32(x)
		finite32(y)
		finite32(z)
		checkBasis(a,b,c,d,e,g,h,i,j)
	end
	return f.arg
end

-- Mutable values may have been edited since the remote snapshot.
local function changed(old: any, new: any): boolean
	if type(old) == "table" or type(old) == "buffer" then return true end
	return old ~= new or (type(old) == "number" and old == 0 and 1 / old ~= 1 / new)
end

-- Composite fields use byte boundaries. Resolve child operations once per definition.
local function codecField(name: string, signature: number, node: Node): Field
	if node.depth > 12 or node.cost > 65536 then error("FastBuffer: nested layout exceeds budget", 3) end
	table.freeze(node)
	return field(name, 0, signature, false, node)
end

-- Fixed byte codecs also work inside collections and ordinary schemas.
local function fixedValue(name: string, bytes: number, put: (WriterState, any) -> (), get: (ReaderState) -> any): Field
	return codecField(name, bytes, {
		depth = 0, cost = 1, put = put, get = get,
		size = function(v: any): number
			if typeof(v) ~= name then error("FastBuffer: expected " .. name, 2) end
			if name == "UDim" then finite32(v.Scale)
			elseif name == "NumberRange" then
				if finite32(v.Min) > finite32(v.Max) then error("FastBuffer: inverted range", 2) end
			elseif name == "Ray" then
				valueSize(Types.Vector3, v.Origin)
				valueSize(Types.Vector3, v.Direction)
			elseif name == "Rect" then
				valueSize(Types.Vector2, v.Min)
				valueSize(Types.Vector2, v.Max)
				if v.Min.X > v.Max.X or v.Min.Y > v.Max.Y then error("FastBuffer: inverted rectangle", 2) end
			end
			return bytes
		end
	})
end

Types.Angle8 = codecField("Angle8", 1, {
	depth = 0, cost = 1,
	size = function(v: any): number
		if type(v) ~= "number" or not (math.abs(v) < math.huge) then error("FastBuffer: expected finite radians", 2) end
		return 1
	end,
	put = function(w: WriterState, v: number)
		Writer.writeUInt8(w, math.round((v % (2 * math.pi)) * (128 / math.pi)) % 256)
	end,
	get = function(r: ReaderState): number return Reader.readUInt8(r) * (math.pi / 128) end
})

Types.UDim = fixedValue("UDim", 8, function(w, v)
	Writer.writeFloat32(w, finite32(v.Scale))
	Writer.writeInt32(w, v.Offset)
end, function(r)
	return UDim.new(finite32(Reader.readFloat32(r)), Reader.readInt32(r))
end)

Types.Vector2int16 = fixedValue("Vector2int16", 4, function(w, v)
	Writer.writeInt16(w, v.X)
	Writer.writeInt16(w, v.Y)
end, function(r)
	return Vector2int16.new(Reader.readInt16(r), Reader.readInt16(r))
end)

local function putIntVector(w: WriterState, v: any)
	Writer.writeInt16(w, v.X)
	Writer.writeInt16(w, v.Y)
	Writer.writeInt16(w, v.Z)
end

local function getIntVector(r: ReaderState): any
	return Vector3int16.new(Reader.readInt16(r), Reader.readInt16(r), Reader.readInt16(r))
end

Types.Vector3int16 = fixedValue("Vector3int16", 6, putIntVector, getIntVector)
Types.Region3int16 = fixedValue("Region3int16", 12, function(w, v)
	putIntVector(w, v.Min)
	putIntVector(w, v.Max)
end, function(r)
	return Region3int16.new(getIntVector(r), getIntVector(r))
end)

Types.BrickColor = fixedValue("BrickColor", 2, function(w, v)
	Writer.writeUInt16(w, v.Number)
end, function(r)
	local id = Reader.readUInt16(r)
	local color = BrickColor.new(id)
	if color.Number ~= id then error("FastBuffer: invalid BrickColor", 2) end
	return color
end)

Types.NumberRange = fixedValue("NumberRange", 8, function(w, v)
	Writer.writeFloat32(w, finite32(v.Min))
	Writer.writeFloat32(w, finite32(v.Max))
end, function(r)
	local low, high = finite32(Reader.readFloat32(r)), finite32(Reader.readFloat32(r))
	if low > high then error("FastBuffer: inverted range", 2) end
	return NumberRange.new(low, high)
end)

Types.Ray = fixedValue("Ray", 24, function(w, v)
	Writer.writeVector3(w, v.Origin)
	Writer.writeVector3(w, v.Direction)
end, function(r)
	return Ray.new(Reader.readVector3(r), Reader.readVector3(r))
end)

Types.Rect = fixedValue("Rect", 16, function(w, v)
	Writer.writeVector2(w, v.Min)
	Writer.writeVector2(w, v.Max)
end, function(r)
	local a, b = Reader.readVector2(r), Reader.readVector2(r)
	if a.X > b.X or a.Y > b.Y then error("FastBuffer: inverted rectangle", 2) end
	return Rect.new(a, b)
end)

local function putWord(data: buffer, offset: number, size: number, value: number)
	if size == 4 then buffer.writeu32(data, offset, value)
	elseif size == 2 then buffer.writeu16(data, offset, value)
	elseif size == 1 then buffer.writeu8(data, offset, value)
	else
		buffer.writeu16(data, offset, value)
		buffer.writeu8(data, offset + 2, bit32.rshift(value, 16))
	end
end

local function getWord(data: buffer, pos: number, bytes: number): number
	if bytes == 4 then return buffer.readu32(data, pos) end
	if bytes == 2 then return buffer.readu16(data, pos) end
	if bytes == 1 then return buffer.readu8(data, pos) end
	return buffer.readu16(data, pos) + buffer.readu8(data, pos + 2) * 65536
end

local function descriptor(f: Field): Node
	if not knownFields[f] then error("FastBuffer: unknown field", 3) end
	local kind, width = f.kind, f.width
	local node = f.node or integerNodes[f]
	if node == nil then
		local put = (Writer :: any)["write" .. kind]
		local get = (Reader :: any)["read" .. kind]
		local size = function(v: any): number return valueSize(f, v) end
		if kind == "UInt" or kind == "Int" then
			local bytes = math.ceil(width / 8)
			local signed = kind == "Int"
			local range = 2 ^ width
			local low = if signed then -range / 2 else 0
			local high = low + range - 1
			size = function(v: any): number
				checkInteger(v, low, high)
				return bytes
			end
			put = function(w: WriterState, v: number)
				local pos = ensureCapacity(w, bytes)
				putWord(w._data, pos, bytes, if v < 0 then v + range else v)
				w._pos = pos + bytes
			end
			get = function(r: ReaderState): number
				local pos = r._pos
				ensureReadable(r, pos, bytes)
				local raw = getWord(r._data, pos, bytes)
				if raw >= range then error("FastBuffer: nonzero integer padding", 2) end
				r._pos = pos + bytes
				return if signed and raw >= range / 2 then raw - range else raw
			end
		elseif kind == "Bool" then
			size = function(v: any): number
				valueSize(f, v)
				return 1
			end
		elseif kind == "String" then
			get = function(r: ReaderState): string return Reader.readString(r, math.min(r._limit, f.arg)) end
		elseif kind == "Vector3Quantized" or kind == "CFrameCompressed" then
			local writeValue, readValue = put, get
			put = function(w: WriterState, v: any) writeValue(w, v, f.arg) end
			get = function(r: ReaderState): any return readValue(r, f.arg) end
		end
		node = { size = size, put = put, get = get, depth = 0, cost = 1 }
		if not f.optional and (kind == "UInt" or kind == "Int") then
			integerNodes[f] = table.freeze(node :: Node)
		end
	end
	local inner: Node = node :: Node
	if not f.optional then return inner end
	return {
		depth = inner.depth, cost = inner.cost,
		size = function(v: any): number return if v == nil then 1 else 1 + inner.size(v) end,
		put = function(w: WriterState, v: any)
			Writer.writeBool(w, v ~= nil)
			if v ~= nil then inner.put(w, v) end
		end,
		get = function(r: ReaderState): any
			if not Reader.readBool(r) then return nil end
			return inner.get(r)
		end
	}
end

local function prefix(bits: number?): (any, any, number)
	if bits == nil then return Writer.writeVarUInt, Reader.readVarUInt, 0 end
	if bits == 8 then return Writer.writeUInt8, Reader.readUInt8, 1 end
	if bits == 16 then return Writer.writeUInt16, Reader.readUInt16, 2 end
	if bits == 32 then return Writer.writeUInt32, Reader.readUInt32, 4 end
	error("FastBuffer: prefix must be 8, 16 or 32 bits", 3)
end

local function limitFor(limit: number?, bytes: number, default: number, cap: number): number
	local maximum = if bytes == 0 then cap else math.min(cap, 2 ^ (8 * bytes) - 1)
	local bound = if limit == nil then math.min(default, maximum) else limit
	checkInteger(bound, 0, maximum)
	return bound
end

-- Positions share a bit stream. CFrames add one bit per row and a rotation tail.
local function spatialArray(frames: boolean, step: number?, axisBits: number?, maxItems: number?, prefixBits: number?): Field
	local unit = positionStep(step)
	local width = if axisBits == nil then 16 else axisBits
	checkInteger(width, 1, 16)
	local writeCount, readCount, bytes = prefix(prefixBits)
	local bound = limitFor(maxItems, bytes, 64, 4096)
	local half = 2 ^ (width - 1)
	local stride = width * 3 + (if frames then 1 else 0)
	local kind = if frames then "CFrame" else "Vector3"
	local name = string.format("%sArray/%d/%d/%d", kind, width, bound, bytes)
	local function checkAxis(v: number)
		checkInteger(math.round(v / unit), -half, half - 1)
	end
	local pairBits = width * 2
	local tailBits = stride - pairBits
	local mask = half * 2 - 1
	return codecField(name, unit, {
		depth = 1, cost = 1 + bound,
		size = function(values: any): number
			plain(values)
			local n = #values
			if n > bound then error("FastBuffer: spatial array limit exceeded", 2) end
			local seen, rotations = 0, 0
			for index, v in values do
				checkInteger(index, 1, n)
				if typeof(v) ~= kind then error("FastBuffer: expected " .. kind, 2) end
				if frames then
					local x,y,z,a,b,c,d,e,f,g,h,i = v:GetComponents()
					checkAxis(x)
					checkAxis(y)
					checkAxis(z)
					if not identityBasis(a,b,c,d,e,f,g,h,i) then
						checkBasis(a,b,c,d,e,f,g,h,i)
						rotations += 1
					end
				else
					checkAxis(v.X)
					checkAxis(v.Y)
					checkAxis(v.Z)
				end
				seen += 1
			end
			if seen ~= n then error("FastBuffer: sparse spatial array", 2) end
			return (if bytes == 0 then varUIntSize(n) else bytes) + math.ceil(n * stride / 8) + rotations * 6
		end,
		put = function(w: WriterState, values: any)
			local n = #values
			writeCount(w, n)
			local size = math.ceil(n * stride / 8)
			local pos = ensureCapacity(w, size)
			local bit, tail = pos * 8, pos + size
			local data = w._data
			if n * stride % 8 ~= 0 then buffer.writeu8(data, tail - 1, 0) end
			for j = 1, n do
				local v = values[j]
				local x,y,z: number
				if frames then
					local px,py,pz,a,b,c,d,e,f,g,h,i = v:GetComponents()
					x,y,z = px,py,pz
					local rotated = not identityBasis(a,b,c,d,e,f,g,h,i)
					buffer.writebits(data, bit + 3 * width, 1, if rotated then 1 else 0)
					if rotated then
						if tail + 6 > w._limit then error("FastBuffer: rotation exceeds packet", 2) end
						putRotation(data, tail, matrixRotation(a,b,c,d,e,f,g,h,i))
						tail += 6
					end
				else
					x,y,z = v.X,v.Y,v.Z
				end
				buffer.writebits(data, bit, width, math.round(x / unit))
				buffer.writebits(data, bit + width, width, math.round(y / unit))
				buffer.writebits(data, bit + 2 * width, width, math.round(z / unit))
				bit += stride
			end
			w._pos = tail
		end,
		get = function(r: ReaderState): any
			local n = readCount(r)
			if n > bound then error("FastBuffer: invalid spatial count", 2) end
			local size = math.ceil(n * stride / 8)
			local data, pos = r._data, r._pos
			ensureReadable(r, pos, size)
			local bit, tail = pos * 8, pos + size
			local used = n * stride % 8
			if used ~= 0 and bit32.rshift(buffer.readu8(data, tail - 1), used) ~= 0 then error("FastBuffer: nonzero spatial padding", 2) end
			local values: any = table.create(n)
			for j = 1, n do
				-- Two reads cover three signed axes and the optional rotation bit.
				local pair = buffer.readbits(data, bit, pairBits)
				local last = buffer.readbits(data, bit + pairBits, tailBits)
				local x = (bit32.bxor(bit32.band(pair, mask), half) - half) * unit
				local y = (bit32.bxor(bit32.rshift(pair, width), half) - half) * unit
				local z = (bit32.bxor(bit32.band(last, mask), half) - half) * unit
				if not frames then
					values[j] = Vector3.new(x,y,z)
				elseif last <= mask then
					values[j] = CFrame.new(x,y,z)
				else
					ensureReadable(r, tail, 6)
					values[j] = CFrame.new(x,y,z, getRotation(data, tail))
					tail += 6
				end
				bit += stride
			end
			r._pos = tail
			return values
		end
	})
end

function Types.Vector3Array(step: number?, axisBits: number?, maxItems: number?, prefixBits: number?): Field
	return spatialArray(false, step, axisBits, maxItems, prefixBits)
end

function Types.CFrameArray(step: number?, axisBits: number?, maxItems: number?, prefixBits: number?): Field
	return spatialArray(true, step, axisBits, maxItems, prefixBits)
end

local function payloadField(binary: boolean, limit: number?, bits: number?): Field
	local writeCount, readCount, bytes = prefix(bits)
	local bound = limitFor(limit, bytes, 65535, MAX_CAPACITY)
	local kind = if binary then "Buffer" else "Text"
	return codecField(kind .. tostring(bytes), bound, {
		depth = 0, cost = 1,
		size = function(v: any): number
			if type(v) ~= (if binary then "buffer" else "string") then error("FastBuffer: invalid payload type", 2) end
			local n = if binary then buffer.len(v) else #v
			if n > bound then error("FastBuffer: payload too long", 2) end
			return n + (if bytes == 0 then varUIntSize(n) else bytes)
		end,
		put = function(w: WriterState, v: any)
			local n = if binary then buffer.len(v) else #v
			writeCount(w, n)
			local pos = ensureCapacity(w, n)
			if n > 0 then
				if binary then buffer.copy(w._data, pos, v) else buffer.writestring(w._data, pos, v) end
			end
			w._pos = pos + n
		end,
		get = function(r: ReaderState): any
			local n = readCount(r)
			if n > bound then error("FastBuffer: payload limit exceeded", 2) end
			local pos = r._pos
			ensureReadable(r, pos, n)
			r._pos = pos + n
			if not binary then return buffer.readstring(r._data, pos, n) end
			local data = buffer.create(n)
			if n > 0 then buffer.copy(data, 0, r._data, pos, n) end
			return data
		end
	})
end

function Types.Buffer(maxBytes: number?, prefixBits: number?): Field
	return payloadField(true, maxBytes, prefixBits)
end

function Types.Text(maxBytes: number?, prefixBits: number?): Field
	return payloadField(false, maxBytes, prefixBits)
end

local function shape(names: {string}, fields: {Field}, bytes: number): number
	local hash = 2166136260
	for i, name in names do hash = hashField(hash, name, fields[i], i) end
	return bit32.bxor(hash, bytes)
end

function Types.Struct(definition: {[string]: Field}): Field
	plain(definition)
	local names: {string} = {}
	local known: {[string]: boolean} = {}
	for name, f in definition do
		if type(name) ~= "string" or name == "" or not knownFields[f] then error("FastBuffer: invalid struct member", 2) end
		if #names >= 4096 then error("FastBuffer: too many members", 2) end
		names[#names + 1] = name
		known[name] = true
	end
	if #names == 0 then error("FastBuffer: empty struct", 2) end
	table.sort(names)
	local fields: {Field} = {}
	local sizes, puts, gets = {}, {}, {}
	local depth, cost = 0, 1
	for i, name in names do
		local f = definition[name]
		local item = descriptor(f)
		fields[i] = f
		sizes[i], puts[i], gets[i] = item.size, item.put, item.get
		depth = math.max(depth, item.depth)
		cost += item.cost
	end
	return codecField("Struct", shape(names, fields, 0), {
		depth = depth + 1, cost = cost,
		size = function(v: any): number
			plain(v)
			for k in v do
				if not known[k] then error("FastBuffer: unexpected struct member", 2) end
			end
			local total = 0
			for i, name in names do total += sizes[i](v[name]) end
			return total
		end,
		put = function(w: WriterState, v: any)
			for i, name in names do puts[i](w, v[name]) end
		end,
		get = function(r: ReaderState): any
			local out: Record = {}
			for i, name in names do out[name] = gets[i](r) end
			return out
		end
	})
end

local function collection(key: Field?, value: Field, limit: number?, bits: number?): Field
	local item = descriptor(value)
	if value.optional then error("FastBuffer: put optional fields inside a struct", 3) end
	local writeCount, readCount, bytes = prefix(bits)
	local bound = limitFor(limit, bytes, 64, 4096)
	local keyNode: Node? = nil
	local depth, cost = item.depth, item.cost
	if key then
		local kind = key.kind
		if key.optional or not (kind == "String" or kind == "UInt" or kind == "Int" or kind == "VarInt" or kind == "VarUInt" or string.sub(kind,1,4) == "Text") then
			error("FastBuffer: map keys must be required integers or strings", 3)
		end
		keyNode = descriptor(key)
		cost += 1
	end
	local signature = if key then shape({"key","value"},{key,value},bytes) else shape({"item"},{value},bytes)
	return codecField((if key then "Map" else "List") .. tostring(bound), signature, {
		depth = depth + 1, cost = 1 + cost * bound,
		size = function(v: any): number
			plain(v)
			local n, total = 0, 0
			local length = if keyNode then 0 else #v
			for k, child in v do
				n += 1
				if n > bound then error("FastBuffer: collection limit exceeded", 2) end
				if keyNode then total += keyNode.size(k) else checkInteger(k, 1, length) end
				total += item.size(child)
			end
			if not keyNode and n ~= length then error("FastBuffer: sparse list", 2) end
			return total + (if bytes == 0 then varUIntSize(n) else bytes)
		end,
		put = function(w: WriterState, v: any)
			if keyNode then
				local keys: {any} = {}
				for k in v do keys[#keys + 1] = k end
				table.sort(keys)
				writeCount(w, #keys)
				for _, k in keys do
					keyNode.put(w, k)
					item.put(w, v[k])
				end
			else
				writeCount(w, #v)
				for i = 1, #v do item.put(w, v[i]) end
			end
		end,
		get = function(r: ReaderState): any
			local n = readCount(r)
			if n > bound or n > r._end - r._pos then error("FastBuffer: invalid collection count", 2) end
			local out: any = if keyNode then {} else table.create(n)
			local previous: any = nil
			for i = 1, n do
				if keyNode then
					local k = keyNode.get(r)
					if previous ~= nil and not (previous < k) then error("FastBuffer: unordered or duplicate map key", 2) end
					out[k] = item.get(r)
					previous = k
				else
					out[i] = item.get(r)
				end
			end
			return out
		end
	})
end

-- Small fields use a byte accumulator. At most seven bits carry into the next value.
local function putSmall(w: WriterState, values: any, width: number, flag: boolean, zigzag: boolean, base: number)
	local data, pos = w._data, w._pos
	local pending, used = 0, 0
	local mask = 2 ^ width - 1
	for i = 1, #values do
		local v = values[i]
		local code = if flag then (if v then 1 else 0) elseif zigzag then (if v < 0 then -2 * v - 1 else 2 * v) else bit32.band(v - base, mask)
		pending = bit32.bor(pending, bit32.lshift(code, used))
		used += width
		if used >= 8 then
			buffer.writeu8(data, pos, pending)
			pos += 1
			used -= 8
			pending = bit32.rshift(pending, 8)
		end
	end
	if used > 0 then
		buffer.writeu8(data, pos, pending)
		pos += 1
	end
	w._pos = pos
end

local function getSmall(r: ReaderState, n: number, width: number, flag: boolean, zigzag: boolean, base: number, high: number, relative: boolean): any
	local data, pos = r._data, r._pos
	local out: any = table.create(n)
	local pending, used = 0, 0
	local range = 2 ^ width
	for i = 1, n do
		if used < width then
			pending = bit32.bor(pending, bit32.lshift(buffer.readu8(data, pos), used))
			used += 8
			pos += 1
		end
		local raw = bit32.band(pending, range - 1)
		pending = bit32.rshift(pending, width)
		used -= width
		if flag then out[i] = raw ~= 0
		elseif relative then
			if raw + base > high then error("FastBuffer: integer out of range", 2) end
			out[i] = raw + base
		elseif zigzag then
			local half = bit32.rshift(raw, 1)
			out[i] = if raw % 2 == 0 then half else -half - 1
		else out[i] = if raw > high then raw - range else raw end
	end
	if pending ~= 0 then error("FastBuffer: nonzero array padding", 2) end
	r._pos = pos
	return out
end

-- Lists preserve byte padding per element. Packed arrays pad only the last byte.
local function fixedArray(item: Field, limit: number?, bits: number?, packed: boolean): Field
	local writeCount, readCount, bytes = prefix(bits)
	local bound = limitFor(limit, bytes, 64, 4096)
	local width = item.width
	local stride = if packed then width else math.ceil(width / 8) * 8
	local step = stride / 8
	local aligned = stride % 8 == 0
	local flag, signed = item.kind == "Bool", item.kind == "Int"
	local range = 2 ^ width
	local low = if signed then -range / 2 else 0
	local high = low + range - 1
	local signature = shape({"item"}, {item}, bytes)
	return codecField((if packed then "PackedArray" else "List") .. tostring(bound), signature, {
		depth = 1, cost = 1 + bound,
		size = function(values: any): number
			local n: number
			if flag then
				plain(values)
				n = #values
				if n > bound then error("FastBuffer: array limit exceeded", 2) end
				local seen = 0
				for k, v in values do
					checkInteger(k, 1, n)
					if type(v) ~= "boolean" then error("FastBuffer: expected boolean", 2) end
					seen += 1
				end
				if seen ~= n then error("FastBuffer: sparse array", 2) end
			else
				n = arraySize(values, bound, low, high)
			end
			return (if bytes == 0 then varUIntSize(n) else bytes) + math.ceil(n * stride / 8)
		end,
		put = function(w: WriterState, values: any)
			local n = #values
			writeCount(w, n)
			local size = math.ceil(n * stride / 8)
			local pos = ensureCapacity(w, size)
			local data = w._data
			if not aligned and width <= 7 then
				putSmall(w, values, width, flag, false, 0)
				return
			end
			w._pos = pos + size
			if not aligned then
				if n * stride % 8 ~= 0 then buffer.writeu8(data, w._pos - 1, 0) end
				local bit = pos * 8
				for i = 1, n do
					local v = values[i]
					buffer.writebits(data, bit, width, if flag then (if v then 1 else 0) else v)
					bit += width
				end
			elseif flag then
				for i = 1, n do buffer.writeu8(data, pos + i - 1, if values[i] then 1 else 0) end
			else
				for i = 1, n do
					local v = values[i]
					putWord(data, pos, step, if v < 0 then v + range else v)
					pos += step
				end
			end
		end,
		get = function(r: ReaderState): any
			local n = readCount(r)
			if n > bound then error("FastBuffer: invalid array count", 2) end
			local pos, data = r._pos, r._data
			local size = math.ceil(n * stride / 8)
			ensureReadable(r, pos, size)
			if not aligned and width <= 7 then return getSmall(r, n, width, flag, false, 0, high, false) end
			local tail = n * stride % 8
			if tail ~= 0 and bit32.rshift(buffer.readu8(data, pos + size - 1), tail) ~= 0 then error("FastBuffer: nonzero array padding", 2) end
			local values: any = table.create(n)
			local bit = pos * 8
			for i = 1, n do
				local raw = if aligned then getWord(data, pos, step) else buffer.readbits(data, bit, width)
				if raw >= range then error("FastBuffer: invalid array element", 2) end
				values[i] = if flag then raw ~= 0 elseif raw > high then raw - range else raw
				pos += step
				bit += stride
			end
			r._pos += size
			return values
		end
	})
end

function Types.PackedArray(item: Field, maxItems: number?, prefixBits: number?): Field
	if not knownFields[item] or item.optional or item.width == 0 then error("FastBuffer: expected required Bool, UInt or Int", 2) end
	return fixedArray(item, maxItems, prefixBits, true)
end

local function unsignedCode(v: number, signed: boolean): number
	if not signed then return v end
	return if v < 0 then -2 * v - 1 else 2 * v
end

local function signedValue(v: number, signed: boolean): number
	if not signed then return v end
	local half = bit32.rshift(v, 1)
	return if v % 2 == 0 then half else -half - 1
end

-- 0..32 are direct widths, 33 is VarUInt, 64..96 are offsets from the minimum.
local function arrayPlan(values: {number}, n: number, signed: boolean, low: number?, high: number?): (number, number, number)
	if n == 0 then
		if next(values) ~= nil then error("FastBuffer: sparse array", 3) end
		return 0, 0, 0
	end
	local minimum, maximum, largest, variable = math.huge, -math.huge, 0, 0
	local seen = 0
	for key, v in values do
		if low ~= nil and high ~= nil then
			checkInteger(key, 1, n)
			checkInteger(v, low, high)
		end
		seen += 1
		local code = unsignedCode(v, signed)
		if code > largest then largest = code end
		if v < minimum then minimum = v end
		if v > maximum then maximum = v end
		variable += varUIntSize(code)
	end
	if seen ~= n then error("FastBuffer: sparse array", 3) end
	local width = 32 - bit32.countlz(largest)
	local size = math.ceil(n * width / 8)
	local span = 32 - bit32.countlz(maximum - minimum)
	local relative = varUIntSize(unsignedCode(minimum, signed)) + math.ceil(n * span / 8)
	if relative < size and relative <= variable then return 64 + span, relative, minimum end
	if variable < size then return 33, variable, 0 end
	return width, size, 0
end

function Types.AdaptiveArray(item: Field, maxItems: number?, prefixBits: number?): Field
	if not knownFields[item] or item.optional or (item.kind ~= "Int" and item.kind ~= "UInt") then error("FastBuffer: expected required Int or UInt", 2) end
	local writeCount, readCount, bytes = prefix(prefixBits)
	local bound = limitFor(maxItems, bytes, 64, 4096)
	local signed, width = item.kind == "Int", item.width
	local low = if signed then -(2 ^ (width - 1)) else 0
	local high = low + 2 ^ width - 1
	local function measureArray(values: any): (number, number, number)
		plain(values)
		local n = #values
		if n > bound then error("FastBuffer: array exceeds write limit", 3) end
		local mode, size, base = arrayPlan(values, n, signed, low, high)
		return (if bytes == 0 then varUIntSize(n) else bytes) + 1 + size, mode, base
	end
	local function emitArray(w: WriterState, values: any, total: number, mode: number, base: number)
		local n = #values
		local size = total - 1 - (if bytes == 0 then varUIntSize(n) else bytes)
		writeCount(w, n)
		local pos = ensureCapacity(w, 1 + size)
		local data = w._data
		buffer.writeu8(data, pos, mode)
		pos += 1
		w._pos = pos + size
		if mode == 33 then
			for i = 1, n do pos = encodeVarUInt(data, pos, unsignedCode(values[i], signed)) end
			return
		end
		local relative = mode >= 64
		if relative then pos = encodeVarUInt(data, pos, unsignedCode(base, signed)) end
		local stride = mode % 64
		if stride == 0 then return end
		if stride <= 8 then
			w._pos = pos
			putSmall(w, values, stride, false, signed and not relative, base)
			return
		end
		if stride % 8 == 0 then
			local step = stride / 8
			for i = 1, n do
				local v = values[i]
				putWord(data, pos, step, if relative then v - base else unsignedCode(v, signed))
				pos += step
			end
			return
		end
		if n * stride % 8 ~= 0 then buffer.writeu8(data, w._pos - 1, 0) end
		local bit = pos * 8
		for i = 1, n do
			local v = values[i]
			buffer.writebits(data, bit, stride, if relative then v - base else unsignedCode(v, signed))
			bit += stride
		end
	end
	local plan: ArrayPlan = table.freeze({measure = measureArray, emit = emitArray})
	return codecField("AdaptiveArray" .. tostring(bound), shape({"item"}, {item}, bytes), {
		depth = 1, cost = 1 + bound, plan = plan,
		size = function(values: any): number return (measureArray(values)) end,
		put = function(w: WriterState, values: any)
			local n = #values
			local mode, size, base = arrayPlan(values, n, signed, nil, nil)
			emitArray(w, values, (if bytes == 0 then varUIntSize(n) else bytes) + 1 + size, mode, base)
		end,
		get = function(r: ReaderState): any
			local n = readCount(r)
			if n > bound then error("FastBuffer: invalid adaptive array count", 2) end
			local mode = Reader.readUInt8(r)
			if n == 0 and mode ~= 0 then error("FastBuffer: invalid empty array mode", 2) end
			if mode == 33 then
				ensureReadable(r, r._pos, n)
				local out: {number} = table.create(n) :: {number}
				for i = 1, n do
					local v = signedValue(Reader.readVarUInt(r), signed)
					if v < low or v > high then error("FastBuffer: integer out of range", 2) end
					out[i] = v
				end
				return out
			end
			local relative = mode >= 64
			local stride = if relative then mode - 64 else mode
			if stride > width then error("FastBuffer: invalid adaptive width", 2) end
			local base = if relative then signedValue(Reader.readVarUInt(r), signed) else 0
			if base < low or base > high then error("FastBuffer: invalid array minimum", 2) end
			if stride == 0 then return table.create(n, base) end
			local size = math.ceil(n * stride / 8)
			local data, pos = r._data, r._pos
			ensureReadable(r, pos, size)
			if stride <= 8 then return getSmall(r, n, stride, false, signed and not relative, base, high, relative) end
			local tail = n * stride % 8
			if tail ~= 0 and bit32.rshift(buffer.readu8(data, pos + size - 1), tail) ~= 0 then error("FastBuffer: nonzero array padding", 2) end
			local out: {number} = table.create(n) :: {number}
			local bit = pos * 8
			for i = 1, n do
				local raw = if stride % 8 == 0 then getWord(data, bit / 8, stride / 8) else buffer.readbits(data, bit, stride)
				local v = if relative then base + raw else signedValue(raw, signed)
				if v > high then error("FastBuffer: integer out of range", 2) end
				out[i] = v
				bit += stride
			end
			r._pos += size
			return out
		end
	})
end

function Types.List(item: Field, maxItems: number?, prefixBits: number?): Field
	if knownFields[item] and not item.optional and item.width > 0 then return fixedArray(item, maxItems, prefixBits, false) end
	return collection(nil, item, maxItems, prefixBits)
end

function Types.Map(key: Field, value: Field, maxItems: number?, prefixBits: number?): Field
	if not knownFields[key] then error("FastBuffer: invalid key descriptor", 2) end
	return collection(key, value, maxItems, prefixBits)
end

local lastEnum: any = nil
local lastEnumField: Field? = nil

function Types.EnumItem(enum: any): Field
	if typeof(enum) ~= "Enum" then error("FastBuffer: expected Enum", 2) end
	if lastEnumField and lastEnum == enum then return lastEnumField end
	local values: {[number]: any} = {}
	for _, item in enum:GetEnumItems() do values[item.Value] = item end
	local descriptorField = codecField("Enum/" .. tostring(enum), 0, {
		depth = 0, cost = 1,
		size = function(v: any): number
			if typeof(v) ~= "EnumItem" or values[v.Value] ~= v then error("FastBuffer: wrong enum item", 2) end
			checkInteger(v.Value, MIN_I32, MAX_I32)
			return valueSize(Types.VarInt, v.Value)
		end,
		put = function(w: WriterState, v: any) Writer.writeVarInt(w, v.Value) end,
		get = function(r: ReaderState): any
			local item = values[Reader.readVarInt(r)]
			if item == nil then error("FastBuffer: unknown enum value", 2) end
			return item
		end
	})
	lastEnum, lastEnumField = enum, descriptorField
	return descriptorField
end

local function sequence(color: boolean): Field
	local name = if color then "ColorSequence" else "NumberSequence"
	local stride = if color then 7 else 12
	return codecField(name, stride, {
		depth = 1, cost = 21,
		size = function(v: any): number
			if typeof(v) ~= name then error("FastBuffer: wrong sequence type", 2) end
			local points = v.Keypoints
			local n = #points
			checkInteger(n, 2, 20)
			local last = 0
			for i, p in points do
				local time = finite32(p.Time)
				if time < last or time > 1 or (i == 1 and time ~= 0) or (i == n and time ~= 1) then error("FastBuffer: invalid sequence times", 2) end
				last = time
				if color then valueSize(Types.Color3, p.Value)
				else
					finite32(p.Value)
					finite32(p.Envelope)
				end
			end
			return 1 + n * stride
		end,
		put = function(w: WriterState, v: any)
			local points = v.Keypoints
			Writer.writeUInt8(w, #points)
			for _, point in points do
				Writer.writeFloat32(w, finite32(point.Time))
				if color then
					Writer.writeColor3(w, point.Value)
				else
					Writer.writeFloat32(w, finite32(point.Value))
					Writer.writeFloat32(w, finite32(point.Envelope))
				end
			end
		end,
		get = function(r: ReaderState): any
			local n = Reader.readUInt8(r)
			checkInteger(n, 2, 20)
			ensureReadable(r, r._pos, stride * n)
			local points: {any} = table.create(n)
			local last = 0
			for i = 1, n do
				local time = finite32(Reader.readFloat32(r))
				if time < last or time > 1 or (i == 1 and time ~= 0) or (i == n and time ~= 1) then error("FastBuffer: invalid sequence times", 2) end
				last = time
				if color then
					points[i] = ColorSequenceKeypoint.new(time, Reader.readColor3(r))
				else
					points[i] = NumberSequenceKeypoint.new(time, finite32(Reader.readFloat32(r)), finite32(Reader.readFloat32(r)))
				end
			end
			return if color then ColorSequence.new(points) else NumberSequence.new(points)
		end
	})
end

Types.ColorSequence = sequence(true)
Types.NumberSequence = sequence(false)

-- Dynamic values have stable numeric IDs. Only primitive keys are accepted.
local dynamicNames = {"boolean","number","string","buffer","Vector2","Vector3","CFrame","Color3","UDim","UDim2","NumberRange","Rect","Vector2int16","Vector3int16","Ray","BrickColor","Region3int16"}
local dynamicIds: {[string]: number} = {}
local dynamicNodes: {Node} = {}
for id, name in dynamicNames do
	local f = (Types :: any)[name]
	if id == 1 then f = Types.Bool
	elseif id == 2 then f = Types.Float64
	elseif id == 3 then f = Types.String()
	elseif id == 4 then f = Types.Buffer() end
	dynamicIds[name] = id
	dynamicNodes[id] = descriptor(f)
end

local function keyLess(a: any, b: any): boolean
	if type(a) ~= type(b) then return type(a) == "number" end
	return a < b
end

function Types.Table(maxEntries: number?, maxDepth: number?): Field
	local limit = if maxEntries == nil then 256 else maxEntries
	local depth = if maxDepth == nil then 4 else maxDepth
	checkInteger(limit, 0, 4096)
	checkInteger(depth, 1, 12)
	local function walk(v: any, w: WriterState?, level: number, budget: number): (number, number)
		if level > depth then error("FastBuffer: cyclic or too deep table", 3) end
		plain(v)
		local keys: {any}? = if w then {} else nil
		local count = 0
		for k in v do
			if type(k) ~= "string" and type(k) ~= "number" then error("FastBuffer: unsupported key", 3) end
			if count >= budget then error("FastBuffer: table entry limit", 3) end
			count += 1
			if keys then keys[count] = k end
		end
		budget -= count
		if w and keys then
			table.sort(keys, keyLess)
			Writer.writeVarUInt(w, #keys)
		end
		local total = varUIntSize(count)
		for index, entry in (keys or v) do
			local k = if keys then entry else index
			local child = v[k]
			local keyId = if type(k) == "number" then 2 else 3
			local id = if type(child) == "table" then 0 else dynamicIds[typeof(child)]
			if id == nil then error("FastBuffer: unsupported table value", 3) end
			local keyCodec = dynamicNodes[keyId]
			total += 2 + keyCodec.size(k)
			if w then
				Writer.writeUInt8(w, keyId)
				Writer.writeUInt8(w, id)
				keyCodec.put(w, k)
			end
			if id == 0 then
				local sub, remaining = walk(child, w, level + 1, budget)
				budget = remaining
				total += sub
			else
				local node = dynamicNodes[id]
				total += node.size(child)
				if w then node.put(w, child) end
			end
		end
		return total, budget
	end
	local function unpackTable(r: ReaderState, level: number, budget: number): (any, number)
		if level > depth then error("FastBuffer: table too deep", 3) end
		local count = Reader.readVarUInt(r)
		if count > budget or count * 4 > r._end - r._pos then error("FastBuffer: invalid table count", 3) end
		budget -= count
		local output: any = {}
		local last: any = nil
		for _ = 1, count do
			local keyId, id = Reader.readUInt8(r), Reader.readUInt8(r)
			if (keyId ~= 2 and keyId ~= 3) or id > #dynamicNodes then error("FastBuffer: invalid table tag", 3) end
			local k = dynamicNodes[keyId].get(r)
			if k ~= k or (last ~= nil and not keyLess(last, k)) then error("FastBuffer: invalid key order", 3) end
			last = k
			if id == 0 then
				output[k], budget = unpackTable(r, level + 1, budget)
			else
				output[k] = dynamicNodes[id].get(r)
			end
		end
		return output, budget
	end
	return codecField("Table" .. tostring(depth), limit, {
		depth = depth, cost = 1 + limit * 2,
		size = function(v: any): number return (walk(v, nil, 1, limit)) end,
		put = function(w: WriterState, v: any) walk(v, w, 1, limit) end,
		get = function(r: ReaderState): any return (unpackTable(r, 1, limit)) end
	})
end

type Getter = (Record) -> number

local function integerValue(v: any, low: number, high: number): number
	if type(v) ~= "number" or v < low or v > high or v ~= math.floor(v) then error("FastBuffer: integer out of range", 3) end
	return if v < 0 then v - 2 * low else v
end

local function fieldValue(v: any, flag: boolean, low: number, high: number): number
	if not flag then return integerValue(v, low, high) end
	if type(v) ~= "boolean" then error("FastBuffer: expected boolean", 3) end
	return if v then 1 else 0
end

local function wordGetter(slots: {Slot}, first: number, last: number): Getter
	local a = slots[first]
	local key, flag, low, high = a.name, a.flag, a.low, a.high
	if first == last then
		return function(record: Record): number
			return fieldValue(record[key], flag, low, high)
		end
	end
	if last == first + 1 then
		local b = slots[last]
		local k, f, lo, hi, scale = b.name, b.flag, b.low, b.high, 2 ^ a.width
		return function(record: Record): number
			return fieldValue(record[key], flag, low, high) + fieldValue(record[k], f, lo, hi) * scale
		end
	end
	if last == first + 3 and a.width == 8 and a.low == 0 then
		local b, c, d = slots[first + 1], slots[first + 2], slots[last]
		if b.width == 8 and c.width == 8 and d.width == 8 and b.low == 0 and c.low == 0 and d.low == 0 then
			local k2, k3, k4 = b.name, c.name, d.name
			return function(record: Record): number
				local x = integerValue(record[key], 0, 255)
				local y = integerValue(record[k2], 0, 255)
				local z = integerValue(record[k3], 0, 255)
				local w = integerValue(record[k4], 0, 255)
				return x + y * 256 + z * 65536 + w * 16777216
			end
		end
	end
	local left = wordGetter(slots, first, first + 1)
	local right = wordGetter(slots, first + 2, last)
	local scale = 2 ^ (slots[first + 2].bit - a.bit)
	return function(record: Record): number
		return left(record) + right(record) * scale
	end
end

local function checkKeys(record: Record, count: number)
	plain(record)
	local n = 0
	for _ in record do
		n += 1
		if n > count then break end
	end
	if n ~= count then error("FastBuffer: wrong fixed field count", 3) end
end

-- Uniform 32-bit records can keep the validated values in registers.
local function widePack(slots: {Slot}, header: number, tag: number, bytes: number): Pack?
	local count = #slots
	if count < 4 or count > 8 then return nil end
	local low, high = slots[1].low, slots[1].high
	for _, slot in slots do
		if slot.width ~= 32 or slot.low ~= low then return nil end
	end
	local a, b, c, d = slots[1].name, slots[2].name, slots[3].name, slots[4].name
	local e, f = if count >= 5 then slots[5].name else nil, if count >= 6 then slots[6].name else nil
	local g, h = if count >= 7 then slots[7].name else nil, if count >= 8 then slots[8].name else nil
	return function(_self: Layout, data: buffer, record: Record): number
		if buffer.len(data) < bytes then error("FastBuffer: destination too small", 3) end
		checkKeys(record, count)
		local v1 = integerValue(record[a], low, high)
		local v2 = integerValue(record[b], low, high)
		local v3 = integerValue(record[c], low, high)
		local v4 = integerValue(record[d], low, high)
		if e then
			local v5 = integerValue(record[e], low, high)
			local v6 = if f then integerValue(record[f], low, high) else 0
			local v7 = if g then integerValue(record[g], low, high) else 0
			local v8 = if h then integerValue(record[h], low, high) else 0
			buffer.writeu32(data, header + 16, v5)
			if f then buffer.writeu32(data, header + 20, v6) end
			if g then buffer.writeu32(data, header + 24, v7) end
			if h then buffer.writeu32(data, header + 28, v8) end
		end
		if header > 0 then buffer.writeu32(data, 0, tag) end
		buffer.writeu32(data, header, v1)
		buffer.writeu32(data, header + 4, v2)
		buffer.writeu32(data, header + 8, v3)
		buffer.writeu32(data, header + 12, v4)
		return bytes
	end
end

-- Stage at most eight words in locals. Only the last word may include padding.
local function compilePack(slots: {Slot}, header: number, tag: number, bytes: number, rowWord: Getter?): Pack?
	local count = #slots
	if count > 12 or bytes - header > 32 then return nil end
	local wide = widePack(slots, header, tag, bytes)
	if wide then return wide end
	local getters: {Getter} = {}
	local sizes: {number} = {}
	local first = 1
	while first <= count do
		if #getters == 8 then return nil end
		local start = slots[first].bit
		local last = first - 1
		for i = first, count do
			local bits = slots[i].bit + slots[i].width - start
			if bits > 32 then break end
			if bits % 8 == 0 or i == count then last = i end
		end
		if last < first then return nil end
		getters[#getters + 1] = rowWord or wordGetter(slots, first, last)
		sizes[#sizes + 1] = math.ceil((slots[last].bit + slots[last].width - start) / 8)
		first = last + 1
	end
	local one, two, three, four = getters[1], getters[2], getters[3], getters[4]
	local a, b, c, d = sizes[1], sizes[2] or 0, sizes[3] or 0, sizes[4] or 0
	local p, q, r = header + a, header + a + b, header + a + b + c
	local five, six, seven, eight = getters[5], getters[6], getters[7], getters[8]
	local e, f, g, h = sizes[5], sizes[6] or 0, sizes[7] or 0, sizes[8] or 0
	local t = r + d
	if #getters == 3 then
		return function(_self: Layout, data: buffer, record: Record): number
			if buffer.len(data) < bytes then error("FastBuffer: destination too small", 3) end
			checkKeys(record, count)
			local x, y, z = one(record), two(record), three(record)
			if header > 0 then buffer.writeu32(data, 0, tag) end
			putWord(data, header, a, x)
			putWord(data, p, b, y)
			putWord(data, q, c, z)
			return bytes
		end
	end
	return function(_self: Layout, data: buffer, record: Record): number
		if buffer.len(data) < bytes then error("FastBuffer: destination too small", 3) end
		checkKeys(record, count)
		-- Every getter rejects nil, so the count also rules out unknown keys.
		local v1 = one(record)
		local v2 = if two then two(record) else 0
		local v3 = if three then three(record) else 0
		local v4 = if four then four(record) else 0
		if five then
			local v5 = five(record)
			local v6 = if six then six(record) else 0
			local v7 = if seven then seven(record) else 0
			local v8 = if eight then eight(record) else 0
			putWord(data, t, e, v5)
			if f > 0 then putWord(data, t + e, f, v6) end
			if g > 0 then putWord(data, t + e + f, g, v7) end
			if h > 0 then putWord(data, t + e + f + g, h, v8) end
		end
		if header > 0 then buffer.writeu32(data, 0, tag) end
		putWord(data, header, a, v1)
		if b > 0 then putWord(data, p, b, v2) end
		if c > 0 then putWord(data, q, c, v3) end
		if d > 0 then putWord(data, r, d, v4) end
		return bytes
	end
end

-- Required integer and Boolean snapshots have a constant layout.
local function storeBits(data: buffer, bit: number, width: number, value: number)
	if bit % 8 == 0 then
		if width == 8 then buffer.writeu8(data, bit / 8, value); return end
		if width == 16 then buffer.writeu16(data, bit / 8, value); return end
		if width == 32 then buffer.writeu32(data, bit / 8, value); return end
	end
	buffer.writebits(data, bit, width, value)
end

local function validatePacked(layout: Layout, record: Record, data: buffer?, shift: number?)
	plain(record)
	local count = 0
	local names = layout.names
	for name, value in record do
		local slot = names[name]
		if not slot then error("FastBuffer: unexpected record key", 3) end
		if slot.flag then
			if type(value) ~= "boolean" then error("FastBuffer: expected boolean", 3) end
			if data then buffer.writebits(data, (shift or 0) + slot.bit, 1, if value then 1 else 0) end
		else
			if type(value) ~= "number" or not (value >= slot.low and value <= slot.high and value == math.floor(value)) then error("FastBuffer: integer out of range", 3) end
			if data then storeBits(data, (shift or 0) + slot.bit, slot.width, value) end
		end
		count += 1
	end
	if count ~= #layout.slots then error("FastBuffer: missing fixed field", 3) end
end

local function checkPacked(layout: Layout, record: Record): number
	if layout.packedBytes > layout.limit then error("FastBuffer: schema packet too large", 3) end
	validatePacked(layout, record, nil)
	return layout.packedBytes
end

-- Only private, newly allocated packets can be written during validation.
local function encodePacked(layout: Layout, record: Record): buffer
	if layout.packedBytes > layout.limit then error("FastBuffer: schema packet too large", 3) end
	local data = buffer.create(layout.packedBytes)
	if layout.header > 0 then buffer.writeu32(data, 0, layout.tag) end
	validatePacked(layout, record, data)
	return data
end

local function writePacked(layout: Layout, record: Record, data: buffer)
	if buffer.len(data) < layout.packedBytes then error("FastBuffer: destination too small", 3) end
	if layout.header > 0 then buffer.writeu32(data, 0, layout.tag) end
	if layout.padding > 0 then buffer.writeu8(data, layout.packedBytes - 1, 0) end
	for _, slot in layout.slots do
		local value = record[slot.name]
		if slot.flag then value = if value then 1 else 0 end
		storeBits(data, slot.bit, slot.width, value)
	end
end

local function loadBits(data: buffer, bit: number, width: number): number
	if width == 1 then return bit32.extract(buffer.readu8(data, math.floor(bit / 8)), bit % 8) end
	if bit % 8 == 0 then
		if width == 8 then return buffer.readu8(data, bit / 8) end
		if width == 16 then return buffer.readu16(data, bit / 8) end
		if width == 32 then return buffer.readu32(data, bit / 8) end
	end
	return buffer.readbits(data, bit, width)
end

local function readPacked(layout: Layout, data: buffer, length: number, target: Record?): Record
	if length ~= layout.packedBytes or (layout.header > 0 and buffer.readu32(data, 0) ~= layout.tag) then error("FastBuffer: wrong schema or length", 3) end
	local pad = layout.padding
	if pad > 0 and bit32.rshift(buffer.readu8(data, length - 1), 8 - pad) ~= 0 then error("FastBuffer: nonzero padding", 3) end
	local result: Record = target or table.clone(layout.template)
	if target then table.clear(target) end
	for _, slot in layout.slots do
		local bit, load = slot.bit, slot.load
		local raw: number
		if load == 32 then raw = buffer.readu32(data, bit / 8)
		elseif load == 8 then raw = buffer.readu8(data, bit / 8)
		elseif load == 16 then raw = buffer.readu16(data, bit / 8)
		elseif load == -1 then raw = bit32.extract(buffer.readu8(data, math.floor(bit / 8)), bit % 8)
		elseif load == -8 then raw = bit32.extract(buffer.readu16(data, math.floor(bit / 8)), bit % 8, 8)
		else raw = buffer.readbits(data, bit, slot.width) end
		if slot.flag then
			result[slot.name] = raw ~= 0
		elseif raw > slot.high then
			result[slot.name] = raw + 2 * slot.low
		else
			result[slot.name] = raw
		end
	end
	return result
end

-- A single reference to literal zero only needs its field index.
type References = number | {[number]: number}
local function measure(layout: Layout, record: Record, base: Record?, revision: number?): (number, number, References?)
	if base ~= nil and layout.packedBytes > 0 then
		checkInteger(revision :: number, 0, MAX_U32)
		validatePacked(layout, record, nil)
		checkRecord(layout, base)
		local bits = layout.header * 8 + 32 + #layout.slots
		for _, slot in layout.slots do
			local old = base[slot.name]
			if old == nil then error("FastBuffer: missing baseline field", 3) end
			fieldValue(old, slot.flag, slot.low, slot.high)
			if changed(old, record[slot.name]) then bits += slot.width end
		end
		local bytes = math.ceil(bits / 8)
		if bytes > layout.limit then error("FastBuffer: schema packet too large", 3) end
		return bytes, bits, nil
	end
	checkRecord(layout, record)
	if base ~= nil then
		checkInteger(revision :: number, 0, MAX_U32)
		checkRecord(layout, base)
	end
	local bits = layout.header * 8 + (if base ~= nil then 32 else 0)
	local bytes = 0
	local refs: References? = nil
	local seen: {[string]: number}? = nil
	local first, second = nil :: string?, nil :: string?
	local literals = 0
	for index, slot in layout.slots do
		local f, v = slot.field, record[slot.name]
		if v == nil and not f.optional then error("FastBuffer: missing " .. slot.name, 3) end
		if base ~= nil then
			local old = base[slot.name]
			if old == nil and not f.optional then error("FastBuffer: missing baseline field", 3) end
			bits += 1
			if old ~= nil then valueSize(f, old) end
			if not changed(old, v) then continue end
		end
		if f.optional then bits += 1 end
		if v == nil then continue end
		bits += f.width
		local size: number
		if f.width > 0 then
			fieldValue(v, slot.flag, slot.low, slot.high)
			continue
		elseif f.kind == "String" then
			if type(v) ~= "string" or #v > f.arg then error("FastBuffer: invalid schema string", 3) end
			size = #v + varUIntSize(#v)
		else
			size = valueSize(f, v)
		end
		if f.kind == "String" and layout.dedup then
			bits += 1
			if first == nil then
				first = v
				literals = 1
			else
				local id = if v == first then 0 elseif v == second then 1 elseif seen then seen[v] else nil
				if id ~= nil and varUIntSize(id) <= size then
					if not refs and id == 0 then
						refs = index
					else
						local map: {[number]: number} = if type(refs) == "table" then refs else {}
						if type(refs) == "number" then map[refs] = 0 end
						map[index] = id
						refs = map
					end
					size = varUIntSize(id)
				elseif index < #layout.slots then
					if literals == 1 then
						second = v
					else
						seen = seen or {}
						seen[v] = literals
					end
					literals += 1
				end
			end
		end
		bytes += size
	end
	bytes += math.ceil(bits / 8)
	if bytes > layout.limit then error("FastBuffer: schema packet too large", 3) end
	return bytes, bits, refs
end

local function writePacket(layout: Layout, record: Record, base: Record?, revision: number?, data: buffer, bytes: number, bits: number, refs: References?)
	if buffer.len(data) < bytes then error("FastBuffer: destination too small", 3) end
	local writer: WriterState? = nil
	if bits % 8 ~= 0 then buffer.writeu8(data, math.floor(bits / 8), 0) end
	local delta = base ~= nil
	if layout.header > 0 then buffer.writeu32(data, 0, if delta then bit32.bxor(layout.tag, 0x80000000) else layout.tag) end
	local bit = layout.header * 8
	if delta then
		buffer.writeu32(data, layout.header, revision :: number)
		bit += 32
	end
	local pos = math.ceil(bits / 8)
	for index, slot in layout.slots do
		local f, v = slot.field, record[slot.name]
		if base ~= nil then
			local dirty = changed(base[slot.name], v)
			if dirty and not f.optional and f.width > 0 and f.width < 32 then
				local raw = if slot.flag then (if v then 1 else 0) else v
				buffer.writebits(data, bit, f.width + 1, raw * 2 + 1)
				bit += f.width + 1
				continue
			end
			buffer.writebits(data, bit, 1, if dirty then 1 else 0)
			bit += 1
			if not dirty then continue end
		end
		local k = f.kind
		if f.optional then
			if v == nil then
				buffer.writebits(data, bit, 1, 0)
				bit += 1
				continue
			elseif k ~= "String" or not layout.dedup then
				buffer.writebits(data, bit, 1, 1)
				bit += 1
			end
		end
		if f.width > 0 then
			local raw = if k == "Bool" then (if v then 1 else 0) else v
			buffer.writebits(data, bit, f.width, raw)
			bit += f.width
		elseif k == "String" then
			local id = if refs == index then 0 elseif type(refs) == "table" then refs[index] else nil
			if layout.dedup then
				if f.optional then
					buffer.writebits(data, bit, 2, if id then 3 else 1)
					bit += 2
				else
					buffer.writebits(data, bit, 1, if id then 1 else 0)
					bit += 1
				end
			end
			if id == 0 then
				buffer.writeu8(data, pos, 0)
				pos += 1
			elseif id then
				pos = encodeVarUInt(data, pos, id)
			else
				local length = #v
				if length < 128 then
					buffer.writeu8(data, pos, length)
					pos += 1
				else
					pos = encodeVarUInt(data, pos, length)
				end
				if length > 0 then buffer.writestring(data, pos, v) end
				pos += length
			end
		elseif k == "VarUInt" then
			pos = encodeVarUInt(data, pos, v)
		elseif k == "VarInt" then
			pos = encodeVarUInt(data, pos, if v < 0 then -2*v-1 else 2*v)
		else
			local w: WriterState = writer or { _data = data, _pos = pos, _capacity = bytes, _limit = bytes, _fixed = true }
			w._pos = pos
			if k == "Vector3Quantized" then Writer.writeVector3Quantized(w, v, f.arg)
			elseif k == "CFrameCompressed" then Writer.writeCFrameCompressed(w, v, f.arg)
			else slot.put(w, v) end
			writer, pos = w, w._pos
		end
	end
	assert(pos == bytes and bit == bits, "FastBuffer: layout mismatch")
end

local function encodeRecord(layout: Layout, record: Record, base: Record?, revision: number?): buffer
	local bytes, bits, refs = measure(layout, record, base, revision)
	local data = buffer.create(bytes)
	writePacket(layout, record, base, revision, data, bytes, bits, refs)
	return data
end

local function flagAt(data: buffer, bit: number): number
	return bit32.extract(buffer.readu8(data, math.floor(bit / 8)), bit % 8)
end

-- Call only after descriptor validation has bounded depth and cardinality.
local function detach(v: any): any
	if type(v) == "buffer" then
		local copy = buffer.create(buffer.len(v))
		buffer.copy(copy, 0, v)
		return copy
	elseif type(v) == "table" then
		local out: any = {}
		for k, child in v do out[k] = detach(child) end
		return out
	end
	return v
end

function Schema.snapshot(self: Layout, record: Record): Record
	measure(self, record, nil, nil)
	return detach(record)
end

local function decodeRecord(layout: Layout, data: buffer, base: Record?, revision: number?, count: number?): Record
	local length = if count == nil then buffer.len(data) else count
	checkInteger(length, 0, math.min(buffer.len(data), layout.limit))
	if base == nil and layout.packedBytes > 0 then return readPacked(layout, data, length, nil) end
	if length < layout.header then error("FastBuffer: truncated input", 3) end
	local tag = if base ~= nil then bit32.bxor(layout.tag, 0x80000000) else layout.tag
	if layout.header > 0 and buffer.readu32(data, 0) ~= tag then error("FastBuffer: wrong schema or packet mode", 3) end
	if base ~= nil then
		checkInteger(revision :: number, 0, MAX_U32)
		if length < layout.header + 4 or buffer.readu32(data, layout.header) ~= revision then error("FastBuffer: stale baseline", 3) end
		checkRecord(layout, base)
	end
	local bit = layout.header * 8 + (if base == nil then 0 else 32)
	local last = length * 8
	local result: Record = table.clone(layout.template)
	local copyBudget = layout.limit
	-- Keep the first three byte fields in locals and allocate only for overflow.
	local p1, p2, p3, total = 0, 0, 0, 0
	local extra: {number}? = nil
	for index, slot in layout.slots do
		local f, name = slot.field, slot.name
		if base ~= nil then
			local old = base[name]
			if old == nil and not f.optional then error("FastBuffer: missing baseline field", 3) end
			local oldBytes = if old ~= nil then valueSize(f, old) else 0
			if bit >= last then error("FastBuffer: truncated change mask", 3) end
			bit += 1
			if flagAt(data, bit - 1) == 0 then
				if old ~= nil then
					copyBudget -= oldBytes
					if copyBudget < 0 then error("FastBuffer: baseline copy limit exceeded", 3) end
					result[name] = detach(old)
				end
				continue
			end
		end
		if f.optional then
			if bit >= last then error("FastBuffer: truncated presence mask", 3) end
			bit += 1
			if flagAt(data, bit - 1) == 0 then continue end
		end
		if f.width > 0 then
			if bit + f.width > last then error("FastBuffer: truncated field", 3) end
			local raw = if f.width == 1 then flagAt(data, bit) else buffer.readbits(data, bit, f.width)
			bit += f.width
			if f.kind == "Bool" then result[name] = raw ~= 0
			elseif raw > slot.high then result[name] = raw + 2 * slot.low
			else result[name] = raw end
		else
			local ref = false
			if f.kind == "String" and layout.dedup then
				if bit >= last then error("FastBuffer: truncated string flag", 3) end
				ref = flagAt(data, bit) ~= 0
				bit += 1
			end
			local code = if ref then -index else index
			total += 1
			if total == 1 then p1 = code
			elseif total == 2 then p2 = code
			elseif total == 3 then p3 = code
			else
				extra = extra or {}
				extra[total - 3] = code
			end
		end
	end
	local padding = (-bit) % 8
	if padding > 0 and bit32.rshift(buffer.readu8(data, math.floor(bit / 8)), 8 - padding) ~= 0 then error("FastBuffer: nonzero padding", 3) end
	local pos = (bit + padding) / 8
	local state: ReaderState? = nil
	local first, second = nil :: string?, nil :: string?
	local strings: {string}? = nil
	for i = 1, total do
		local index = if i == 1 then p1 elseif i == 2 then p2 elseif i == 3 then p3 else (extra :: {number})[i - 3]
		local slot = layout.slots[math.abs(index)]
		local f, name = slot.field, slot.name
		local k = f.kind
		if k == "String" then
			if pos >= length then error("FastBuffer: truncated string", 3) end
			local n = buffer.readu8(data, pos)
			if n < 128 then pos += 1 else n, pos = decodeVarUInt(data, pos, length) end
			if index < 0 then
				local value = if n == 0 then first elseif n == 1 then second elseif strings then strings[n - 1] else nil
				if value == nil or #value > f.arg then error("FastBuffer: invalid string reference", 3) end
				result[name] = value
			else
				if n > f.arg or n > length - pos then error("FastBuffer: invalid string length", 3) end
				local value = if n == 0 then "" else buffer.readstring(data, pos, n)
				pos += n
				if layout.dedup and i < total then
					if first == nil then first = value
					elseif second == nil then second = value
					else
						strings = strings or {}
						strings[#strings + 1] = value
					end
				end
				result[name] = value
			end
		elseif k == "VarUInt" or k == "VarInt" then
			local raw: number
			raw, pos = decodeVarUInt(data, pos, length)
			if k == "VarInt" then
				local magnitude = bit32.rshift(raw, 1)
				raw = if raw % 2 == 0 then magnitude else -magnitude - 1
			end
			result[name] = raw
		else
			local reader: ReaderState = state or { _data = data, _start = 0, _pos = pos, _end = length, _limit = layout.limit }
			reader._pos = pos
			if k == "Vector3Quantized" then result[name] = Reader.readVector3Quantized(reader, f.arg)
			elseif k == "CFrameCompressed" then result[name] = Reader.readCFrameCompressed(reader, f.arg)
			else result[name] = slot.get(reader) end
			state, pos = reader, reader._pos
		end
	end
	if pos ~= length then error("FastBuffer: trailing schema bytes", 3) end
	return result
end

-- One schema tag, a canonical row count, then contiguous records with no inter-row padding.
local function batchLimit(layout: Layout, count: number)
	if layout.packedBytes == 0 then error("FastBuffer: batch requires fixed Bool/Int/UInt fields", 3) end
	if count > 4096 or count * #layout.slots > 65536 then error("FastBuffer: batch exceeds row or field limit", 3) end
end

local function batchShape(layout: Layout, rows: {Record}): (number, number)
	plain(rows)
	local count = #rows
	batchLimit(layout, count)
	local bits = count * layout.rowBits
	local size = layout.header + varUIntSize(count) + math.ceil(bits / 8)
	if size > layout.limit then error("FastBuffer: batch too large", 3) end
	return size, count
end

local function planBatch(layout: Layout, rows: {Record}): (number, number)
	local size, count = batchShape(layout, rows)
	local seen = 0
	for i, row in rows do
		checkInteger(i, 1, count)
		checkPacked(layout, row)
		seen += 1
	end
	if seen ~= count then error("FastBuffer: sparse batch", 3) end
	return size, count
end

local function writeBatch(layout: Layout, rows: {Record}, data: buffer, size: number, count: number, owned: boolean)
	if buffer.len(data) < size then error("FastBuffer: destination too small", 3) end
	if layout.header > 0 then buffer.writeu32(data, 0, bit32.bxor(layout.tag, 0x40000000)) end
	local pos = encodeVarUInt(data, layout.header, count)
	if count * layout.rowBits % 8 ~= 0 then buffer.writeu8(data, size - 1, 0) end
	local shift = (pos - layout.header) * 8
	if owned then
		-- Private packets can validate as they write. Indices determine wire order.
		local seen = 0
		local get = layout.rowWord
		for i, row in rows do
			checkInteger(i, 1, count)
			local offset = (i - 1) * layout.rowBits
			if get then
				checkKeys(row, #layout.slots)
				buffer.writebits(data, pos * 8 + offset, layout.rowBits, get(row))
			else
				validatePacked(layout, row, data, shift + offset)
			end
			seen += 1
		end
		if seen ~= count then error("FastBuffer: sparse batch", 3) end
		return
	end
	local get = layout.rowWord
	if get and #layout.slots >= 3 then
		local bit = pos * 8
		for i = 1, count do
			buffer.writebits(data, bit, layout.rowBits, get(rows[i]))
			bit += layout.rowBits
		end
		return
	end
	local slots, stride = layout.slots, layout.rowBits
	if layout.padding ~= 0 then
		for i = 1, count do
			local row = rows[i]
			for _, slot in slots do
				local v = row[slot.name]
				buffer.writebits(data, shift + slot.bit, slot.width, if slot.flag then (if v then 1 else 0) else v)
			end
			shift += stride
		end
		return
	end
	for i = 1, count do
		local row = rows[i]
		for _, slot in layout.slots do
			local value = row[slot.name]
			if slot.flag then value = if value then 1 else 0 end
			storeBits(data, shift + slot.bit, slot.width, value)
		end
		shift += layout.rowBits
	end
end

function Schema.batchSize(self: Layout, rows: {Record}): number
	return (planBatch(self, rows))
end

function Schema.encodeBatch(self: Layout, rows: {Record}): buffer
	local size, count = batchShape(self, rows)
	local data = buffer.create(size)
	writeBatch(self, rows, data, size, count, true)
	return data
end

function Schema.encodeBatchInto(self: Layout, target: buffer, rows: {Record}): number
	local size, count = planBatch(self, rows)
	writeBatch(self, rows, target, size, count, false)
	return size
end

local function batchHeader(self: Layout, data: buffer, bytes: number?): (number, number)
	local length = if bytes == nil then buffer.len(data) else bytes
	checkInteger(length, self.header + 1, math.min(self.limit, buffer.len(data)))
	if self.header > 0 and buffer.readu32(data, 0) ~= bit32.bxor(self.tag, 0x40000000) then error("FastBuffer: wrong batch tag", 2) end
	local count, pos = buffer.readu8(data, self.header), self.header + 1
	if count >= 128 then
		count, pos = decodeVarUInt(data, self.header, length)
	end
	batchLimit(self, count)
	local bits = count * self.rowBits
	if pos + math.ceil(bits / 8) ~= length then error("FastBuffer: wrong batch length", 2) end
	local pad = (-bits) % 8
	if pad > 0 and bit32.rshift(buffer.readu8(data, length - 1), 8 - pad) ~= 0 then error("FastBuffer: invalid batch padding", 2) end
	return count, (pos - self.header) * 8
end

local function batchRow(self: Layout, data: buffer, index: number, bytes: number?, target: Record?): Record
	local count, shift = batchHeader(self, data, bytes)
	checkInteger(index, 1, count)
	shift += (index - 1) * self.rowBits
	local row = target or table.clone(self.template)
	if target then table.clear(target) end
	for _, slot in self.slots do
		local raw = loadBits(data, shift + slot.bit, slot.width)
		if slot.flag then row[slot.name] = raw ~= 0
		elseif raw > slot.high then row[slot.name] = raw + 2 * slot.low
		else row[slot.name] = raw end
	end
	return row
end

function Schema.decodeBatchRow(self: Layout, data: buffer, index: number, bytes: number?): Record
	return batchRow(self, data, index, bytes, nil)
end

function Schema.decodeBatchRowInto(self: Layout, target: Record, data: buffer, index: number, bytes: number?): Record
	plain(target)
	if table.isfrozen(target) then error("FastBuffer: frozen destination", 2) end
	return batchRow(self, data, index, bytes, target)
end

function Schema.decodeBatch(self: Layout, data: buffer, bytes: number?): {Record}
	local count, shift = batchHeader(self, data, bytes)
	local rows: {Record} = table.create(count) :: {Record}
	local headerBits = self.header * 8
	local width = self.rowBits
	for i = 1, count do
		local row = table.clone(self.template)
		local word = if width <= 32 then buffer.readbits(data, shift + headerBits, width) else nil
		for _, slot in self.slots do
			local raw: number
			if word then raw = bit32.extract(word, slot.bit - headerBits, slot.width)
			elseif width % 8 ~= 0 then raw = buffer.readbits(data, shift + slot.bit, slot.width)
			else raw = loadBits(data, shift + slot.bit, slot.width) end
			if slot.flag then row[slot.name] = raw ~= 0
			elseif raw > slot.high then row[slot.name] = raw + 2 * slot.low
			else row[slot.name] = raw end
		end
		rows[i] = row
		shift += self.rowBits
	end
	return rows
end

function Schema.tryDecodeBatch(self: Layout, data: buffer, bytes: number?): ({Record}?, string?)
	local ok, rows = pcall(Schema.decodeBatch, self, data, bytes)
	if ok then return rows, nil end
	return nil, tostring(rows)
end

function Schema.fixedSize(self: Layout): number?
	return if self.packedBytes > 0 then self.packedBytes else nil
end

function Schema.decodeInto(self: Layout, target: Record, data: buffer, count: number?): Record
	plain(target)
	if table.isfrozen(target) then error("FastBuffer: frozen destination", 2) end
	if self.packedBytes > 0 then
		local length = if count == nil then buffer.len(data) else count
		checkInteger(length, 0, math.min(buffer.len(data), self.limit))
		return readPacked(self, data, length, target)
	end
	local result = decodeRecord(self, data, nil, nil, count)
	table.clear(target)
	for name, value in result do target[name] = value end
	return target
end

function Schema.size(self: Layout, record: Record): number
	if self.packedBytes > 0 then return checkPacked(self, record) end
	return (measure(self, record, nil, nil))
end

function Schema.encode(self: Layout, record: Record): buffer
	if self.packedBytes > 0 then return encodePacked(self, record) end
	return encodeRecord(self, record, nil, nil)
end

function Schema.decode(self: Layout, data: buffer): Record
	if self.packedBytes > 0 and self.packedBytes <= self.limit then return readPacked(self, data, buffer.len(data), nil) end
	return decodeRecord(self, data, nil, nil, nil)
end

function Schema.deltaSize(self: Layout, base: Record, record: Record, revision: number): number
	plain(base)
	return (measure(self, record, base, revision))
end

function Schema.encodeDelta(self: Layout, base: Record, record: Record, revision: number): buffer
	plain(base)
	return encodeRecord(self, record, base, revision)
end

function Schema.decodeDelta(self: Layout, base: Record, data: buffer, revision: number): Record
	plain(base)
	return decodeRecord(self, data, base, revision, nil)
end

function Schema.encodeInto(self: Layout, target: buffer, record: Record): number
	if self.packedBytes > 0 then
		local size = checkPacked(self, record)
		writePacked(self, record, target)
		return size
	end
	local bytes, bits, refs = measure(self, record, nil, nil)
	writePacket(self, record, nil, nil, target, bytes, bits, refs)
	return bytes
end

function Schema.encodeDeltaInto(self: Layout, target: buffer, base: Record, record: Record, revision: number): number
	plain(base)
	local bytes, bits, refs = measure(self, record, base, revision)
	writePacket(self, record, base, revision, target, bytes, bits, refs)
	return bytes
end

local function pooled(layout: Layout, pool: Pool, record: Record, base: Record?, revision: number?): (buffer, number)
	local bytes, bits, refs = measure(layout, record, base, revision)
	local data, ticket = pool:acquire(bytes)
	local ok, message = pcall(writePacket, layout, record, base, revision, data, bytes, bits, refs)
	if not ok then
		pool:release(data, ticket)
		error(message, 2)
	end
	return data, ticket
end

function Schema.encodePooled(self: Layout, pool: Pool, record: Record): (buffer, number)
	if self.packedBytes == 0 or self.packedBytes > self.limit then return pooled(self, pool, record, nil, nil) end
	local data, ticket = pool:acquire(self.packedBytes)
	local ok, message = pcall(self.encodeInto, self, data, record)
	if not ok then
		pool:release(data, ticket)
		error(message, 2)
	end
	return data, ticket
end

function Schema.encodeDeltaPooled(self: Layout, pool: Pool, base: Record, record: Record, revision: number): (buffer, number)
	plain(base)
	return pooled(self, pool, record, base, revision)
end

function Schema.tryEncode(self: Layout, record: Record): (buffer?, string?)
	local ok, value = pcall(self.encode, self, record)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Schema.tryDecode(self: Layout, data: buffer): (Record?, string?)
	local ok, value = pcall(Schema.decode, self, data)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Schema.tryEncodeDelta(self: Layout, base: Record, record: Record, revision: number): (buffer?, string?)
	local ok, value = pcall(Schema.encodeDelta, self, base, record, revision)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Schema.tryDecodeDelta(self: Layout, base: Record, data: buffer, revision: number): (Record?, string?)
	local ok, value = pcall(Schema.decodeDelta, self, base, data, revision)
	if ok then return value, nil end
	return nil, tostring(value)
end

export type PacketInfo = {bytes: number, mode: string, tag: number?, revision: number?, headerOK: boolean}
function Schema.inspect(self: Layout, data: buffer): PacketInfo
	local size = buffer.len(data)
	local info: PacketInfo = { bytes = size, mode = "unknown", tag = nil, revision = nil, headerOK = false }
	if self.header == 0 then info.mode = "headerless"; return info end
	if size < 4 then return info end
	local tag = buffer.readu32(data, 0)
	info.tag = tag
	if tag == self.tag then
		info.mode = "snapshot"
	elseif self.packedBytes > 0 and tag == bit32.bxor(self.tag, 0x40000000) then
		info.mode = "batch"
		if size < 5 then return info end
	elseif tag == bit32.bxor(self.tag, 0x80000000) then
		info.mode = "delta"
		if size < 8 then return info end
		info.revision = buffer.readu32(data, 4)
	else
		return info
	end
	info.headerOK = size <= self.limit
	return info
end

function Schema.decodeFrom(self: Layout, data: buffer, count: number): Record
	checkInteger(count, 0, self.limit)
	return decodeRecord(self, data, nil, nil, count)
end

function Schema.decodeDeltaFrom(self: Layout, base: Record, data: buffer, count: number, revision: number): Record
	plain(base)
	checkInteger(count, 0, self.limit)
	return decodeRecord(self, data, base, revision, count)
end

function FastBuffer.schema(definition: {[string]: Field}, options: SchemaOptions?): Schema
	plain(definition)
	local limit, dedup, header = DEFAULT_LIMIT, true, 4
	if options ~= nil then
		plain(options)
		for key in options :: any do
			if key ~= "maxBytes" and key ~= "deduplicate" and key ~= "headerless" then error("FastBuffer: unknown schema option", 2) end
		end
		if options.headerless ~= nil then
			if type(options.headerless) ~= "boolean" then error("FastBuffer: expected boolean", 2) end
			if options.headerless then header = 0 end
		end
		if options.maxBytes ~= nil then
			checkInteger(options.maxBytes, math.max(1,header), MAX_CAPACITY)
			limit = options.maxBytes
		end
		if options.deduplicate ~= nil then
			if type(options.deduplicate) ~= "boolean" then error("FastBuffer: expected boolean", 2) end
			dedup = options.deduplicate
		end
	end
	local order: {string} = {}
	local slots: {Slot} = {}
	local names: {[string]: Slot} = {}
	for name, f in definition do
		if type(name) ~= "string" or name == "" or not knownFields[f] then error("FastBuffer: invalid schema field", 2) end
		if #order >= 4096 then error("FastBuffer: too many fields", 2) end
		order[#order + 1] = name
	end
	if #order == 0 then error("FastBuffer: empty schema", 2) end
	table.sort(order)
	local packed, bit = true, header * 8
	local budget = 0
	local template: Record = {}
	for _, name in order do
		local f = definition[name]
		budget += if f.node then f.node.cost else 1
		if budget > 65536 then error("FastBuffer: schema exceeds field budget", 2) end
		if f.optional or f.width == 0 then packed = false end
		local low = if f.kind == "Int" then -(2 ^ (f.width - 1)) else 0
		local high = if low < 0 then -low - 1 else 2 ^ f.width - 1
		-- Positive codes use aligned loads, negative codes use a shifted byte or bit.
		local load = if f.width == 1 then -1 elseif bit % 8 == 0 then f.width elseif f.width == 8 then -8 else 0
		local slot: Slot = { load = load, flag = f.kind == "Bool", width = f.width, name = name, field = f, bit = bit, low = low, high = high, put = if f.node then f.node.put else (Writer :: any)["write" .. f.kind], get = if f.node then f.node.get else (Reader :: any)["read" .. f.kind] }
		table.freeze(slot)
		slots[#slots + 1] = slot
		names[name] = slot
		if not f.optional then template[name] = false end
		bit += f.width
	end
	table.freeze(slots)
	table.freeze(names)
	table.freeze(template)
	local bytes = if packed then math.ceil(bit / 8) else 0
	local tag = fingerprint(slots, dedup)
	local rowWord = if packed and bit - header * 8 <= 32 and #slots <= 12 then wordGetter(slots, 1, #slots) else nil
	local pack = if packed and bytes <= limit then compilePack(slots, header, tag, bytes, rowWord) else nil
	local encode = Schema.encode
	if pack then
		local put = pack
		encode = function(self: Layout, record: Record): buffer
			local data = buffer.create(bytes)
			put(self, data, record)
			return data
		end
	end
	local layout: Layout = { rowWord = rowWord, encode = encode, encodeInto = pack or Schema.encodeInto, header = header, rowBits = bit - header * 8, template = template, packedBytes = bytes, padding = (-bit) % 8, slots = slots, names = names, tag = tag, limit = limit, dedup = dedup }
	local result = setmetatable(layout, Schema)
	table.freeze(result)
	return result
end

-- Stream codecs are explicitly untagged. A read returns the next byte offset.
local Codec = {}
Codec.__index = Codec
type CodecState = { read node: Node, read limit: number }
export type Codec = typeof(setmetatable({} :: CodecState, Codec))

function Codec.size(self: CodecState, value: any): number
	local n = self.node.size(value)
	if n > self.limit then error("FastBuffer: codec limit exceeded", 2) end
	return n
end

local function putAt(node: Node, target: buffer, start: number, bytes: number, value: any): number
	local stop = start + bytes
	local writer: WriterState = { _data = target, _pos = start, _limit = stop, _capacity = stop, _fixed = true }
	node.put(writer, value)
	if writer._pos ~= stop then error("FastBuffer: inconsistent encoded size", 3) end
	return stop
end

-- Pass the selected encoding in locals. No plan survives a call.
local function plannedWrite(self: CodecState, plan: ArrayPlan, target: buffer?, offset: number, value: any): (buffer, number)
	local size, mode, base = plan.measure(value)
	if size > self.limit then error("FastBuffer: codec limit exceeded", 3) end
	local data = target or buffer.create(size)
	checkInteger(offset, 0, buffer.len(data) - size)
	local stop = offset + size
	local writer: WriterState = { _data = data, _pos = offset, _limit = stop, _capacity = stop, _fixed = true }
	plan.emit(writer, value, size, mode, base)
	if writer._pos ~= stop then error("FastBuffer: inconsistent encoded size", 3) end
	return data, stop
end

function Codec.writeAt(self: CodecState, target: buffer, offset: number, value: any): number
	local plan = self.node.plan
	if plan and target then
		local _, stop = plannedWrite(self, plan, target, offset, value)
		return stop
	end
	local n = Codec.size(self, value)
	checkInteger(offset, 0, buffer.len(target) - n)
	return putAt(self.node, target, offset, n, value)
end

function Codec.encode(self: CodecState, value: any): buffer
	local plan = self.node.plan
	if plan then return (plannedWrite(self, plan, nil, 0, value)) end
	local n = Codec.size(self, value)
	local target = buffer.create(n)
	putAt(self.node, target, 0, n, value)
	return target
end

function Codec.readAt(self: CodecState, data: buffer, offset: number, endOffset: number?): (any, number)
	local length = buffer.len(data)
	local stop = if endOffset == nil then length else endOffset
	checkInteger(stop, 0, length)
	checkInteger(offset, 0, stop)
	local reader: ReaderState = { _data = data, _start = offset, _pos = offset, _end = math.min(stop, offset + self.limit), _limit = self.limit }
	local value = self.node.get(reader)
	return value, reader._pos
end

function Codec.decode(self: CodecState, data: buffer): any
	local value, stop = Codec.readAt(self, data, 0)
	if stop ~= buffer.len(data) then error("FastBuffer: trailing codec bytes", 2) end
	return value
end

function Codec.tryDecode(self: CodecState, data: buffer): (any, string?)
	local ok, value = pcall(Codec.decode, self, data)
	if ok then return value, nil end
	return nil, tostring(value)
end

function Codec.tryEncode(self: CodecState, value: any): (buffer?, string?)
	local ok, data = pcall(Codec.encode, self, value)
	if ok then return data, nil end
	return nil, tostring(data)
end

function FastBuffer.codec(f: Field, maxBytes: number?): Codec
	if not knownFields[f] or f.optional then error("FastBuffer: expected a required root field", 2) end
	local limit = if maxBytes == nil then DEFAULT_LIMIT else maxBytes
	checkInteger(limit, 1, MAX_CAPACITY)
	local node = descriptor(f)
	if not table.isfrozen(node) then table.freeze(node) end
	local state: CodecState = { node = node, limit = limit }
	local result = setmetatable(state, Codec)
	table.freeze(result)
	return result
end

table.freeze(Codec)

function FastBuffer.migrate(source: Schema, destinationSchema: Schema, packet: buffer, transform: ((Record) -> Record)?): buffer
	local record = source:decode(packet)
	if transform ~= nil then record = transform(record) end
	return destinationSchema:encode(record)
end

FastBuffer.Types = table.freeze(Types)
table.freeze(Schema)

table.freeze(BitWriter)
table.freeze(BitReader)
table.freeze(Writer)
table.freeze(Reader)
return table.freeze(FastBuffer)