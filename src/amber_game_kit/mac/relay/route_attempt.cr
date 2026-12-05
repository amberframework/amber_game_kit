module AmberGameKit::Mac
  # One entry of the link's route log, as the page's `routeLog`: `outcome` is
  # "open", "timeout", "failed", "no_free_slot", "short_lived" or "demoted".
  record RouteAttempt, route_name : String, outcome : String
end
