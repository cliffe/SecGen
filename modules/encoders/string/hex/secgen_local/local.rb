#!/usr/bin/ruby
require_relative '../../../../../lib/objects/local_string_encoder.rb'
class HexEncoder < StringEncoder
  def initialize
    super
    self.module_name = 'Hexadecimal Encoder'
  end

  def encode(str)
    # Emit each byte as a fixed two hex digits (zero-padded) so the output can
    # always be read back in sets of 2 (xxd -r -p / CyberChef "From Hex").
    # Iterating over bytes also encodes multi-byte (UTF-8, >0xff) input as its
    # UTF-8 bytes, keeping every unit two digits wide so decoding round-trips.
    encoded_char_array = []
    str.each_byte { |byte| encoded_char_array << format('%02x', byte) }
    encoded_char_array.join
  end
end

HexEncoder.new.run
