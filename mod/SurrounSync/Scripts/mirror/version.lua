-- Mod version, and the protocol number both players must match.

return {
    VERSION = "1.2.1",
    MAX_PLAYERS = 6, -- the host and 5 guests (the bridge's MAX_GUESTS)
    PROTOCOL = 66,   -- 66: up to 6 players, guest slots 1-5 (an older bridge leaves slots 4 and 5 out: players nobody sees), car seats 4 and 5 (vehicles.lua); 65: game build 27632406 (patch 0.8.0c): a zombie's size after the X line's four fields (zombies.lua), medical items on a teammate (treat.lua); 64: a laptop scan's icon goes as "S ..." (a 1.1.2 game crashed on "Q", pings.lua); 63: a laptop scan's icon "Q x y z tex r g b a ug radius tag title" carries its search circle, game build 26730515 (pings.lua); 62: zombies go as a numbered key ("zkey", every 1.5 s) and changes since it, "M id x y z yaw [vel [montage]]" and "P ids" (zombies.lua); 61: zombie archetype 7 = Crawler, an archetype since game build 26467602 (zombies.lua); 60: a put into a container's item (an ammo tin in a crate) carries that item, "cell:rot:slot:holder" (loot.lua); 59: the pose line's segments each after their own "|", a flown FPV quad's "Q ..." among them (drone.lua); 58: a dropped item's parts list "C" carries the last agreed list, merged on arrival (drops.lua); 57:a container take carries how many it moved, L how many to give back (loot.lua); 56: every
                     -- event line carries the sender's clock (events.lua); 55: shared sounds do (audio.lua)
}
