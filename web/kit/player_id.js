// The spelling the relay accepts for a player id: lowercase letters, digits
// and dashes, 1 to 32 of them. Every page module checks ids against this one
// pattern (review 6, R6-n3).
export const PLAYER_ID_PATTERN = /^[a-z0-9-]{1,32}$/;
