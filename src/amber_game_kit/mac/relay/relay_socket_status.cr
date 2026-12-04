module AmberGameKit::Mac
  # One relay socket's state, read once per frame. `last_pong_age_ms` is -1
  # before the first pong; `pongs_received` counts the pongs this socket
  # answered (a ping is answered when it rises); `negotiated_tls_version` is
  # 0 until the task ends; `has_opened` stays true once the socket opened, so
  # a socket that opened and closed between two frames is still judged as one
  # that opened.
  record RelaySocketStatus, state : RelaySocketState, close_code : Int32, error_code : Int32,
    negotiated_tls_version : Int32, last_pong_age_ms : Int32, pongs_received : Int32, has_opened : Bool = false do
    def has_opened? : Bool
      has_opened
    end
  end
end
