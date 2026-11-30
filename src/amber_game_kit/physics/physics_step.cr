module AmberGameKit::Physics
  # What one frame of physics produced: the bodies after it, the clock to keep
  # for the next frame, and how many fixed steps ran.
  record PhysicsStep, list_of_bodies : Array(Body), clock : PhysicsClock, step_count : Int32
end
