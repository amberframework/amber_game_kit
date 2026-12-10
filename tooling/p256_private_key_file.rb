# Writes P-256 private keys in the form Beryl reads: a SEC 1 ECPrivateKey
# (RFC 5915, "EC PRIVATE KEY") whose private scalar is exactly 32 bytes.
#
# The macOS system Ruby links LibreSSL 3.3.6, whose #to_pem and #to_der write
# the scalar without its leading zero bytes, so about 1 key in 250 comes out
# 31 bytes long, and Beryl refuses it ("a P-256 private key is 32 bytes, not
# 31"). RFC 5915 §3 asks for the full width, ceiling(log2(n)/8) = 32 bytes;
# these helpers left-pad the scalar to that width.
require "openssl"
require "securerandom"

module AmberGameKit
  module Tooling
    module P256PrivateKeyFile
      SCALAR_BYTESIZE = 32
      CURVE_NAME = "prime256v1"

      # The key's SEC 1 DER with the scalar padded to 32 bytes, its named
      # curve and its uncompressed public key.
      def self.der(key)
        raise ArgumentError, "not a P-256 key (#{key.group.curve_name})" unless key.group.curve_name == CURVE_NAME
        scalar = key.private_key.to_s(2)
        raise ArgumentError, "a P-256 scalar of #{scalar.bytesize} bytes" if scalar.bytesize > SCALAR_BYTESIZE
        OpenSSL::ASN1::Sequence.new([
          OpenSSL::ASN1::Integer.new(1),
          OpenSSL::ASN1::OctetString.new(("\0" * (SCALAR_BYTESIZE - scalar.bytesize)) + scalar),
          OpenSSL::ASN1::ObjectId.new(CURVE_NAME, 0, :EXPLICIT, :CONTEXT_SPECIFIC),
          OpenSSL::ASN1::BitString.new(key.public_key.to_bn(:uncompressed).to_s(2), 1, :EXPLICIT, :CONTEXT_SPECIFIC)
        ]).to_der
      end

      def self.pem(key)
        pem_block(der(key), "EC PRIVATE KEY")
      end

      # *der* as one PEM block labeled *label*, with 64-character lines.
      def self.pem_block(der, label)
        body = [der].pack("m0").scan(/.{1,64}/).join("\n")
        "-----BEGIN #{label}-----\n#{body}\n-----END #{label}-----\n"
      end

      # Writes *key* to *path*, readable by its owner only. The key goes to a
      # new file in the same directory, created with mode 0600, flushed to
      # disk and then renamed over *path*, so a crash or a full disk leaves
      # either the old file or the new one, never a half-written key (losing
      # authority.key would mean trusting a new authority on every phone).
      def self.write(path, key)
        text = pem(key)
        temporary_path = File.join(File.dirname(path), ".#{File.basename(path)}.#{Process.pid}.#{SecureRandom.hex(8)}.tmp")
        begin
          File.open(temporary_path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.write(text)
            file.flush
            file.fsync
          end
          File.rename(temporary_path, path)
        rescue StandardError
          File.unlink(temporary_path) if File.exist?(temporary_path)
          raise
        end
        sync_directory(File.dirname(path))
        path
      end

      # Whether the key file's private scalar is 32 bytes (SEC 1 or PKCS #8,
      # PEM). False for anything that is not a P-256 key file.
      def self.full_width?(text)
        der = OpenSSL::ASN1.decode(pem_body(text))
        # PKCS #8 wraps the ECPrivateKey in an OCTET STRING after its algorithm.
        der = OpenSSL::ASN1.decode(der.value[2].value) if text.include?("BEGIN PRIVATE KEY")
        der.value[1].value.bytesize == SCALAR_BYTESIZE
      rescue OpenSSL::ASN1::ASN1Error, NoMethodError, TypeError
        false
      end

      # Rewrites the key file at *path* with a 32-byte scalar when it holds a
      # shorter one; the key itself, and so every certificate for it, stays
      # the same. Returns the key.
      #
      # A saved key on another curve (P-384, say) is refused with an
      # ArgumentError, where earlier kits loaded it: Beryl reads only
      # P-256, so such a key could never serve the relay.
      def self.rewrite_to_full_width(path)
        text = File.read(path)
        key = OpenSSL::PKey::EC.new(text)
        curve_name = key.group.curve_name
        raise ArgumentError, "#{path} is not a P-256 key (#{curve_name})" unless curve_name == CURVE_NAME
        write(path, key) unless full_width?(text)
        key
      end

      def self.pem_body(text)
        text[/-----BEGIN [A-Z ]*PRIVATE KEY-----(.*?)-----END/m, 1].to_s.unpack1("m")
      end
      private_class_method :pem_body

      # Flushes the directory entry, so the rename itself survives a crash.
      def self.sync_directory(directory)
        File.open(directory, File::RDONLY) { |handle| handle.fsync }
      rescue SystemCallError
        # A file system that cannot sync a directory still holds a whole key.
        nil
      end
      private_class_method :sync_directory
    end
  end
end
