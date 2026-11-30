module AmberGameKit::Bridge
  # Keeps the last answer alive until the next one: holding the string here
  # stops the wasm32 collector from freeing it while the page copies it out.
  class AnswerHolder
    getter last_output : String = ""

    def answer(text : String) : UInt8*
      @last_output = text
      text.to_unsafe
    end

    def output_size : Int32
      last_output.bytesize
    end
  end
end
