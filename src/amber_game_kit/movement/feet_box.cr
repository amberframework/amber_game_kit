module AmberGameKit::Movement
  # The box around a walker's feet point that must stay clear of blocked
  # tiles. The defaults are the box all three source games use.
  record FeetBox, half_width : Float64 = 5.0, top : Float64 = 4.0, bottom : Float64 = 3.0
end
