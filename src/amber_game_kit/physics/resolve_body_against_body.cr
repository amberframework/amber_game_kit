module AmberGameKit::Physics
  # When two bodies overlap, then they are separated in proportion to their
  # inverse masses and exchange an impulse along the line between their
  # centers, bouncing by the smaller of their restitutions.
  struct ResolveBodyAgainstBody
    def initialize(@first_body : Body, @second_body : Body)
    end

    def perform : {Body, Body}
      offset = @second_body.position - @first_body.position
      distance = offset.length
      reach = @first_body.radius + @second_body.radius
      total_inverse_mass = @first_body.inverse_mass + @second_body.inverse_mass
      return {@first_body, @second_body} if distance >= reach || total_inverse_mass == 0.0

      # Centers on the same spot have no direction between them; part them along +x.
      normal = distance > 0.0 ? offset * (1.0 / distance) : Movement::Point.new(1.0, 0.0)
      correction = normal * ((reach - distance) / total_inverse_mass)
      first = @first_body.moved_to(@first_body.position - correction * @first_body.inverse_mass)
      second = @second_body.moved_to(@second_body.position + correction * @second_body.inverse_mass)

      closing_speed = (second.velocity - first.velocity).dot(normal)
      return {first, second} if closing_speed >= 0.0

      bounce = Math.min(first.restitution, second.restitution)
      impulse = normal * (-(1.0 + bounce) * closing_speed / total_inverse_mass)
      {first.moving_at(first.velocity - impulse * first.inverse_mass), second.moving_at(second.velocity + impulse * second.inverse_mass)}
    end
  end
end
