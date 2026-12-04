module AmberGameKit::Mac
  # The close code the relay ends a socket with once it has moved that
  # socket's seat to a newer one (`Relay::Registry::SEAT_MOVED_CLOSE_CODE`).
  # Kept here because the registry file brings the server side, and PCRE2,
  # into whatever requires it; spec/relay/seat_moved_close_code_spec.cr holds
  # the two equal.
  SEAT_MOVED_CLOSE_CODE = 4001
end
