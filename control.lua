-- Modern Bulk Rail Loaders: Pooled
--
-- Each station has one hidden "pool" container that owns all items. Every
-- visible silo is a proxy-container window onto that pool, so contents are
-- shared by construction and can never get unbalanced between wagons.
-- Wire ONE silo (any of them) to a circuit network to read the true station
-- total; wiring more than one multiplies the reading.

-- One silo entity per station mode, each with its own art.
local SILO_NAMES = {load = "mbrlp-silo", unload = "mbrlp-silo-unload"}
local SILO_MODES = {["mbrlp-silo"] = "load", ["mbrlp-silo-unload"] = "unload"}
local SILO_NAME_LIST = {SILO_NAMES.load, SILO_NAMES.unload}
local POOL_NAME = "mbrlp-pool"
local INSERTER_NAME = "mbrlp-invisible-inserter"

local WAGON_SPACING = 7 -- distance between wagon centres
local SLOT_OFFSET = 3   -- distance from the stop to the first wagon slot

local silo_share = settings.startup["mbrlp-silo-capacity"].value
local max_silos = settings.startup["mbrlp-max-silos"].value

-- How far down the track from its stop the last silo of a station can sit
-- (the longest panel layout leaves two wagon slots for locomotives).
local MAX_REACH = (max_silos + 2) * WAGON_SPACING + SLOT_OFFSET

local function init_storage()
    storage.groups = storage.groups or {}                 -- group id (pool unit_number) -> group
    storage.stop_to_group = storage.stop_to_group or {}   -- train stop unit_number -> group id
    storage.silo_to_group = storage.silo_to_group or {}   -- silo unit_number -> group id
    storage.silo_inserters = storage.silo_inserters or {} -- silo unit_number -> cybersyn helper inserter
    storage.gap_styles = storage.gap_styles or {}         -- train stop unit_number -> "compact"|"normal"|"extra"
    storage.ui_count = storage.ui_count or 5
end

script.on_init(init_storage)

-- ---------------------------------------------------------------------------
-- Groups and pools
-- ---------------------------------------------------------------------------

local function pool_inventory(group)
    return group.pool.get_inventory(defines.inventory.chest)
end

local function silo_count(group)
    local n = 0
    for _, silo in pairs(group.silos) do
        if silo.valid then n = n + 1 end
    end
    return n
end

local function update_pool_bar(group)
    local inv = pool_inventory(group)
    local usable = math.min(silo_count(group) * silo_share, #inv)
    inv.set_bar(usable + 1) -- the bar is the first *blocked* slot
end

local function create_group(surface, position, force, stop)
    local pool = surface.create_entity{name = POOL_NAME, position = position, force = force}
    pool.destructible = false
    local group = {
        id = pool.unit_number,
        pool = pool,
        stop = stop,
        silos = {},
        mode = "load",
        vertical = stop and (stop.direction == defines.direction.north
                          or stop.direction == defines.direction.south) or nil
    }
    storage.groups[group.id] = group
    if stop then storage.stop_to_group[stop.unit_number] = group.id end
    return group
end

local function group_for_stop(stop)
    local group_id = storage.stop_to_group[stop.unit_number]
    local group = group_id and storage.groups[group_id]
    if group and group.pool.valid then return group end
    return create_group(stop.surface, stop.position, stop.force, stop)
end

-- ---------------------------------------------------------------------------
-- Silo entities (mode-dependent: hopper above the wagon / grate under it)
-- ---------------------------------------------------------------------------

-- Silos face along their track, which picks the vertical or horizontal art.
local function silo_direction(group)
    return group.vertical and defines.direction.north or defines.direction.east
end

-- Replace a silo by the silo entity of another mode, keeping its circuit
-- wires. The caller re-attaches the returned silo.
local function replace_silo(silo, name, direction)
    local new = silo.surface.create_entity{
        name = name, position = silo.position, direction = direction, force = silo.force
    }
    for id, connector in pairs(silo.get_wire_connectors(false)) do
        local new_connector = new.get_wire_connector(id, true)
        for _, connection in pairs(connector.connections) do
            new_connector.connect_to(connection.target, false, connection.origin)
        end
    end
    silo.destroy()
    return new
end

-- ---------------------------------------------------------------------------
-- Attaching / removing silos
-- ---------------------------------------------------------------------------

local function attach_silo(silo, group)
    if group.vertical == nil then
        local rail = silo.surface.find_entities_filtered{
            type = "straight-rail", position = silo.position, radius = 1
        }[1]
        group.vertical = not rail
            or rail.direction == defines.direction.north
            or rail.direction == defines.direction.south
    end

    local name, direction = SILO_NAMES[group.mode], silo_direction(group)
    if silo.name ~= name then
        silo = replace_silo(silo, name, direction)
    elseif silo.direction ~= direction then
        silo.direction = direction
    end

    silo.proxy_target_entity = group.pool
    silo.proxy_target_inventory = defines.inventory.chest
    group.silos[silo.unit_number] = silo
    storage.silo_to_group[silo.unit_number] = group.id
    update_pool_bar(group)

    if remote.interfaces["cybersyn"] or remote.interfaces["cybersyn2"] then
        local inserter = silo.surface.create_entity{
            name = INSERTER_NAME,
            position = {x = silo.position.x, y = silo.position.y - 2},
            force = silo.force,
            raise_built = true -- Cybersyn 2 registers equipment from build events
        }
        if inserter then
            inserter.disabled_by_script = true -- detection only; must never move items
            storage.silo_inserters[silo.unit_number] = inserter
        end
    end
end

local function forget_silo(unit_number)
    local inserter = storage.silo_inserters[unit_number]
    if inserter and inserter.valid then inserter.destroy{raise_destroy = true} end
    storage.silo_inserters[unit_number] = nil
    storage.silo_to_group[unit_number] = nil
end

local function destroy_group(group)
    if group.pool.valid then group.pool.destroy() end
    if group.stop and group.stop.valid then
        storage.stop_to_group[group.stop.unit_number] = nil
    end
    storage.groups[group.id] = nil
end

-- Removal triggered by mining/death of a single silo. When the last silo of
-- a group disappears, spill whatever is left in the pool so nothing is lost.
local function detach_silo(unit_number)
    local group_id = storage.silo_to_group[unit_number]
    forget_silo(unit_number)

    local group = group_id and storage.groups[group_id]
    if not group then return end
    group.silos[unit_number] = nil

    if next(group.silos) then
        update_pool_bar(group)
        return
    end
    if group.pool.valid then
        local inv = pool_inventory(group)
        for i = 1, #inv do
            local stack = inv[i]
            if stack.valid_for_read then
                group.pool.surface.spill_item_stack{
                    position = group.pool.position,
                    stack = stack
                }
            end
        end
    end
    destroy_group(group)
end

-- Removal of every silo in a group at once (GUI rebuild). The pool and its
-- contents are kept.
local function remove_all_silos(group)
    for unit_number, silo in pairs(group.silos) do
        forget_silo(unit_number)
        if silo.valid then silo.destroy() end
        group.silos[unit_number] = nil
    end
end

-- Switch a station's mode: every silo that is not the mode's entity facing
-- along the track is replaced.
local function set_group_mode(group, mode)
    group.mode = mode
    local name, direction = SILO_NAMES[mode], silo_direction(group)
    local silos = {}
    for unit_number, silo in pairs(group.silos) do
        if silo.valid and (silo.name ~= name or silo.direction ~= direction) then
            forget_silo(unit_number)
            group.silos[unit_number] = nil
            silos[#silos + 1] = silo
        end
    end
    for _, silo in pairs(silos) do
        attach_silo(silo, group)
    end
end

local function clear_silo_ghosts(stop)
    local radius = 93
    local ghosts = stop.surface.find_entities_filtered{
        name = "entity-ghost",
        ghost_name = SILO_NAME_LIST,
        area = {
            {stop.position.x - radius, stop.position.y - radius},
            {stop.position.x + radius, stop.position.y + radius}
        }
    }
    for _, ghost in pairs(ghosts) do
        if ghost.valid then ghost.destroy() end
    end
end

-- ---------------------------------------------------------------------------
-- Station geometry
-- ---------------------------------------------------------------------------

-- lateral: fixed offset from the stop onto the track centre.
-- axis: the direction trains extend away from the stop.
local RAIL_LAYOUT = {
    [defines.direction.north] = {lateral = {x = -2, y = 0}, axis = {x = 0, y = 1}},
    [defines.direction.east]  = {lateral = {x = 0, y = -2}, axis = {x = -1, y = 0}},
    [defines.direction.south] = {lateral = {x = 2, y = 0},  axis = {x = 0, y = -1}},
    [defines.direction.west]  = {lateral = {x = 0, y = 2},  axis = {x = 1, y = 0}}
}

-- Distance along the track from a stop to a position on one of its wagon
-- slots, within reach of its silos; nil for any other position. A silo
-- anywhere else would never line up with a wagon.
local function track_offset(stop, position)
    local layout = RAIL_LAYOUT[stop.direction]
    if not layout then return end
    local dx = position.x - (stop.position.x + layout.lateral.x)
    local dy = position.y - (stop.position.y + layout.lateral.y)
    local along = dx * layout.axis.x + dy * layout.axis.y
    local across = dx * layout.axis.y - dy * layout.axis.x
    local from_slot = (along - SLOT_OFFSET) % WAGON_SPACING
    local on_slot = math.min(from_slot, WAGON_SPACING - from_slot) < 1
    if math.abs(across) < 1 and on_slot and along > 0 and along <= MAX_REACH then
        return along
    end
end

-- The stop whose track the silo sits on; the nearest one when several
-- stops share the track.
local function stop_for_silo(silo)
    local best, best_along
    local stops = silo.surface.find_entities_filtered{
        type = "train-stop", position = silo.position, radius = MAX_REACH + 3, force = silo.force
    }
    for _, stop in pairs(stops) do
        local along = track_offset(stop, silo.position)
        if along and (not best or along < best_along) then
            best, best_along = stop, along
        end
    end
    return best
end

-- Whether a train stop ghost waits on the track of this silo ghost, as when
-- a whole station is pasted from a blueprint.
local function has_stop_ghost(ghost)
    local stops = ghost.surface.find_entities_filtered{
        name = "entity-ghost", ghost_type = "train-stop",
        position = ghost.position, radius = MAX_REACH + 3, force = ghost.force
    }
    for _, stop in pairs(stops) do
        if track_offset(stop, ghost.position) then return true end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Silo ghosts
-- ---------------------------------------------------------------------------

-- Silos have no recipe, so silo ghosts are revived by script once their
-- stop exists, they sit on a rail and nothing is in the way. A ghost waits
-- for a stop ghost on its track; a ghost with neither is removed.

local function has_rail(surface, position)
    return #surface.find_entities_filtered{
        type = "straight-rail", position = position, radius = 1, limit = 1
    } > 0
end

local function is_silo_ghost(entity)
    return entity.name == "entity-ghost" and SILO_MODES[entity.ghost_name] ~= nil
end

-- Silo ghosts waiting to be revived, by unit number. Created on first use
-- with every silo ghost already in the game, so saves from before ghost
-- tracking pick up their ghosts too.
local function silo_ghosts()
    if not storage.silo_ghosts then
        storage.silo_ghosts = {}
        for _, surface in pairs(game.surfaces) do
            for _, ghost in pairs(surface.find_entities_filtered{name = "entity-ghost", ghost_name = SILO_NAME_LIST}) do
                storage.silo_ghosts[ghost.unit_number] = ghost
            end
        end
    end
    return storage.silo_ghosts
end

local function track_ghost(ghost)
    silo_ghosts()[ghost.unit_number] = ghost
end

local function revive_ghosts()
    local ghosts = silo_ghosts()
    for unit_number, ghost in pairs(ghosts) do
        if not ghost.valid then
            ghosts[unit_number] = nil
        elseif stop_for_silo(ghost) then
            if has_rail(ghost.surface, ghost.position) then
                -- raise_revive lets the build handler attach the new silo
                local _, silo = ghost.revive{raise_revive = true}
                if silo then ghosts[unit_number] = nil end
            end
        elseif not has_stop_ghost(ghost) then
            ghost.destroy()
            ghosts[unit_number] = nil
        end
    end
end

script.on_configuration_changed(function()
    init_storage()
    for _, inserter in pairs(storage.silo_inserters) do
        if inserter.valid then inserter.disabled_by_script = true end
    end
    -- Older versions drew the silo art by script on a single silo entity;
    -- drop the drawings and give each silo its mode's entity and direction.
    if storage.silo_sprites then
        rendering.clear(script.mod_name)
        storage.silo_sprites = nil
    end
    for _, group in pairs(storage.groups) do
        set_group_mode(group, group.mode)
    end
end)

-- ---------------------------------------------------------------------------
-- Cybersyn 2 exact loading
-- ---------------------------------------------------------------------------

local function cs2_query(args)
    local ok, result = pcall(remote.call, "cybersyn2", "query", args)
    if ok and type(result) == "table" then return result.data end
end

-- Returns false when the train has no Cybersyn 2 delivery (load the whole
-- pool), otherwise the list of {name, quality, count} to load, which is empty
-- when this stop is not the delivery's provider.
local function resolve_manifest(train)
    if not remote.interfaces["cybersyn2"] then return false end
    if not settings.global["mbrlp-cs2-exact-loading"].value then return false end

    local vehicles = cs2_query{type = "vehicles", luatrain_ids = {train.id}}
    local vehicle = vehicles and vehicles[1]
    if not (vehicle and vehicle.delivery_id) then return false end

    local deliveries = cs2_query{type = "deliveries", ids = {vehicle.delivery_id}}
    local delivery = deliveries and deliveries[1]
    if not (delivery and delivery.manifest) then return false end

    local stop = train.station
    local node = stop and cs2_query{type = "stop", unit_number = stop.unit_number}
    if not (node and node.id == delivery.from_id) then return {} end

    local manifest = {}
    for key, count in pairs(delivery.manifest) do
        -- Keys are "name" or "name|quality"; fluids share the table.
        local name, quality = string.match(key, "^([^|]+)|?(.*)$")
        if prototypes.item[name] and count > 0 then
            manifest[#manifest + 1] = {
                name = name,
                quality = quality ~= "" and quality or "normal",
                count = count
            }
        end
    end
    return manifest
end

-- The manifest is resolved once per visit and cached on the group.
local function manifest_for(group, train)
    local target = group.target
    if not target or target.train_id ~= train.id then
        target = {train_id = train.id, manifest = resolve_manifest(train)}
        group.target = target
    end
    return target.manifest
end

local function load_exact(train, pool_inv, wagon_invs, manifest)
    for _, want in pairs(manifest) do
        local item = {name = want.name, quality = want.quality}
        local remaining = math.min(
            want.count - train.get_item_count(item),
            pool_inv.get_item_count(item))
        for i, wagon_inv in pairs(wagon_invs) do
            if remaining <= 0 then break end
            item.count = math.ceil(remaining / (#wagon_invs - i + 1))
            local inserted = wagon_inv.insert(item)
            if inserted > 0 then
                item.count = inserted
                pool_inv.remove(item)
                remaining = remaining - inserted
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Wagon transfer
-- ---------------------------------------------------------------------------

local function stopped_wagon_at(silo)
    local wagon = silo.surface.find_entities_filtered{
        position = silo.position,
        type = "cargo-wagon",
        radius = 1,
        limit = 1
    }[1]
    if not wagon then return end

    local state = wagon.train.state
    local stopped = state == defines.train_state.wait_station
        or state == defines.train_state.manual_control_stop
        or (state == defines.train_state.manual_control and wagon.train.speed == 0)
    return stopped and wagon or nil
end

local function process_group(group)
    if not group.pool.valid then return end

    local wagon_invs = {}
    local train
    for unit_number, silo in pairs(group.silos) do
        if silo.valid then
            local wagon = stopped_wagon_at(silo)
            if wagon then
                wagon_invs[#wagon_invs + 1] = wagon.get_inventory(defines.inventory.cargo_wagon)
                train = train or wagon.train
            end
        else
            detach_silo(unit_number)
        end
    end
    if #wagon_invs == 0 then
        group.target = nil
        return
    end

    local pool_inv = pool_inventory(group)
    if group.mode == "unload" then
        for _, wagon_inv in pairs(wagon_invs) do
            for _, item in pairs(wagon_inv.get_contents()) do
                local inserted = pool_inv.insert{name = item.name, count = item.count, quality = item.quality}
                if inserted > 0 then
                    wagon_inv.remove{name = item.name, count = inserted, quality = item.quality}
                end
            end
        end
    else
        local manifest = manifest_for(group, train)
        if manifest then
            load_exact(train, pool_inv, wagon_invs, manifest)
            return
        end
        -- Split each item type evenly across the wagons present, as if every
        -- hopper held its share. A wagon that can't take its share (full,
        -- filtered) leaves the rest to be re-split among the later wagons.
        for _, item in pairs(pool_inv.get_contents()) do
            local remaining = item.count
            for i, wagon_inv in pairs(wagon_invs) do
                local share = math.ceil(remaining / (#wagon_invs - i + 1))
                if share > 0 then
                    local inserted = wagon_inv.insert{name = item.name, count = share, quality = item.quality}
                    if inserted > 0 then
                        pool_inv.remove{name = item.name, count = inserted, quality = item.quality}
                        remaining = remaining - inserted
                    end
                end
                if remaining <= 0 then break end
            end
        end
    end
end

script.on_nth_tick(60, function()
    for _, group in pairs(storage.groups) do
        process_group(group)
    end
    revive_ghosts()
end)

-- Immediate transfer on arrival, only for the group at the stop the train
-- actually arrived at.
script.on_event(defines.events.on_train_changed_state, function(event)
    local train = event.train
    if train.state ~= defines.train_state.wait_station then return end
    local stop = train.station
    if not stop then return end
    local group_id = storage.stop_to_group[stop.unit_number]
    local group = group_id and storage.groups[group_id]
    if group then
        group.target = nil
        process_group(group)
    end
end)

-- ---------------------------------------------------------------------------
-- Placement along the track
-- ---------------------------------------------------------------------------

local function wagon_offsets(count, gap_style)
    local offsets = {}
    for i = 1, count do
        local slot
        if gap_style == "compact" then
            slot = i - 1
        elseif gap_style == "extra" then
            slot = i + 1
        else
            slot = i
        end
        offsets[i] = slot * WAGON_SPACING + SLOT_OFFSET
    end
    return offsets
end

local function classify_position(surface, position)
    local area = {
        {position.x - 2, position.y - 2},
        {position.x + 2, position.y + 2}
    }
    for _, entity in pairs(surface.find_entities_filtered{area = area}) do
        local t = entity.type
        if entity.name ~= POOL_NAME
            and entity.name ~= INSERTER_NAME
            and t ~= "straight-rail"
            and t ~= "corpse"
            and t ~= "resource"
            and t ~= "cargo-wagon"
            and t ~= "locomotive"
            and t ~= "character" then
            return "blocked"
        end
    end
    return has_rail(surface, position) and "free" or "no-rail"
end

local function cybersyn_refresh(stop)
    if not remote.interfaces["cybersyn"] then return end
    local combinators = stop.surface.find_entities_filtered{
        name = "cybersyn-combinator", position = stop.position, radius = 2.2
    }
    if combinators[1] then
        local stop_id = remote.call("cybersyn", "get_id_from_stop", stop)
        if stop_id then
            remote.call("cybersyn", "reset_stop_layout", stop_id, nil, true)
        end
    end
end

local function rebuild_silos(stop, count)
    local group = group_for_stop(stop)

    if count == 0 then
        if not pool_inventory(group).is_empty() then
            game.print("Cannot remove the loaders: the shared pool still contains items.")
            return
        end
        remove_all_silos(group)
        destroy_group(group)
        clear_silo_ghosts(stop)
        cybersyn_refresh(stop)
        return
    end

    remove_all_silos(group)
    clear_silo_ghosts(stop)

    local layout = RAIL_LAYOUT[stop.direction]
    if not layout then
        game.print("Bulk loaders only support straight north/east/south/west stations.")
        return
    end

    local placed, ghosts = 0, 0
    for _, offset in pairs(wagon_offsets(count, storage.gap_styles[stop.unit_number] or "normal")) do
        local position = {
            x = stop.position.x + layout.lateral.x + layout.axis.x * offset,
            y = stop.position.y + layout.lateral.y + layout.axis.y * offset
        }
        local kind = classify_position(stop.surface, position)
        if kind == "free" then
            local silo = stop.surface.create_entity{
                name = SILO_NAMES[group.mode], position = position,
                direction = silo_direction(group), force = stop.force
            }
            attach_silo(silo, group)
            placed = placed + 1
        else
            local ghost = stop.surface.create_entity{
                name = "entity-ghost", inner_name = SILO_NAMES[group.mode],
                position = position, direction = silo_direction(group),
                force = stop.force, expires = false
            }
            if ghost then track_ghost(ghost) end
            ghosts = ghosts + 1
        end
        stop.surface.create_trivial_smoke{name = "smoke-fast", position = position}
    end

    if ghosts > 0 then
        game.print(string.format(
            "Placed %d silo(s) and %d ghost(s). The ghosts turn into silos once obstructions are cleared (or rails added).",
            placed, ghosts))
    end
    cybersyn_refresh(stop)
end

-- Silos only exist as part of a station: a built silo joins the stop on
-- whose track it sits, and one without such a stop is removed again.
-- The first silo of a station sets its mode (a blueprint carries unloading
-- silos for an unloading station); later silos take the station's mode.
local function auto_attach(silo)
    local stop = stop_for_silo(silo)
    if not stop then
        silo.destroy()
        return
    end
    local group = group_for_stop(stop)
    if not next(group.silos) then group.mode = SILO_MODES[silo.name] end
    attach_silo(silo, group)
    -- the station panel refreshes after placing silos; do the same here
    cybersyn_refresh(stop)
end

-- Heat pipes and land mines only use collision layers that rails use too, so
-- the silo's collision mask can't keep them off a silo without also keeping
-- rails off. Undo them by script instead.
local BLOCKED_TYPES = {["heat-pipe"] = true, ["land-mine"] = true}

local function overlaps_silo(entity)
    return entity.surface.count_entities_filtered{
        name = SILO_NAME_LIST, area = entity.bounding_box, limit = 1
    } > 0
end

local function undo_build(entity, event)
    local player = event.player_index and game.get_player(event.player_index)
    if player then
        player.create_local_flying_text{text = "Can't build over a bulk loader silo", create_at_cursor = true}
    end
    if entity.name == "entity-ghost" then
        entity.destroy()
    elseif player then
        player.mine_entity(entity, true)
    elseif event.robot and event.robot.valid then
        entity.mine{inventory = event.robot.get_inventory(defines.inventory.robot_cargo), force = true}
    else
        entity.destroy()
    end
end

script.on_event({
    defines.events.on_built_entity,
    defines.events.on_robot_built_entity,
    defines.events.script_raised_built,
    defines.events.script_raised_revive
}, function(event)
    local entity = event.entity
    if not (entity and entity.valid) then return end
    if SILO_MODES[entity.name] then
        auto_attach(entity)
    elseif is_silo_ghost(entity) then
        track_ghost(entity)
    elseif (BLOCKED_TYPES[entity.type]
            or (entity.name == "entity-ghost" and BLOCKED_TYPES[entity.ghost_type]))
            and overlaps_silo(entity) then
        undo_build(entity, event)
    end
end)

script.on_event({
    defines.events.on_entity_died,
    defines.events.on_player_mined_entity,
    defines.events.on_robot_mined_entity
}, function(event)
    local entity = event.entity
    if SILO_MODES[entity.name] then
        detach_silo(entity.unit_number)
    elseif entity.type == "train-stop" then
        local group_id = storage.stop_to_group[entity.unit_number]
        storage.stop_to_group[entity.unit_number] = nil
        local group = group_id and storage.groups[group_id]
        if group then group.stop = nil end
    end
end)

-- A silo's direction follows its track; undo manual rotation.
script.on_event(defines.events.on_player_rotated_entity, function(event)
    local silo = event.entity
    if not (silo.valid and SILO_MODES[silo.name]) then return end
    local group_id = storage.silo_to_group[silo.unit_number]
    local group = group_id and storage.groups[group_id]
    if group then silo.direction = silo_direction(group) end
end)

-- ---------------------------------------------------------------------------
-- Copy-paste
-- ---------------------------------------------------------------------------

-- Copying train stop settings also copies the bulk loader mode and the
-- locomotive gap used by the station panel.
script.on_event(defines.events.on_entity_settings_pasted, function(event)
    local source, destination = event.source, event.destination
    if not (source.valid and destination.valid
            and source.type == "train-stop" and destination.type == "train-stop") then
        return
    end
    storage.gap_styles[destination.unit_number] = storage.gap_styles[source.unit_number]

    local source_id = storage.stop_to_group[source.unit_number]
    local source_group = source_id and storage.groups[source_id]
    local mode = source_group and source_group.mode or "load"
    local destination_id = storage.stop_to_group[destination.unit_number]
    local group = destination_id and storage.groups[destination_id]
    if not (group and group.pool.valid) then
        if mode == "load" then return end -- a station without a group loads
        group = group_for_stop(destination)
    end
    if group.mode ~= mode then set_group_mode(group, mode) end
end)

-- ---------------------------------------------------------------------------
-- GUI
-- ---------------------------------------------------------------------------

local function build_stop_gui(player, stop)
    local gui = player.gui.relative
    if gui["mbrlp-frame"] then gui["mbrlp-frame"].destroy() end

    local frame = gui.add{
        type = "frame",
        name = "mbrlp-frame",
        direction = "vertical",
        caption = "Bulk loaders",
        anchor = {
            gui = defines.relative_gui_type.train_stop_gui,
            position = defines.relative_gui_position.left
        }
    }

    frame.add{type = "label", name = "mbrlp-wagons-label",
        caption = "Wagons: " .. storage.ui_count}.style.font = "heading-2"
    local adjust = frame.add{type = "flow", direction = "horizontal"}
    adjust.add{type = "button", name = "mbrlp-minus", caption = "-"}.style.maximal_width = 52
    adjust.add{type = "button", name = "mbrlp-plus", caption = "+"}.style.maximal_width = 52

    local buttons = frame.add{type = "flow", name = "mbrlp-buttons", direction = "vertical"}
    for i = 0, storage.ui_count do
        buttons.add{
            type = "button",
            name = "mbrlp-count-" .. i,
            caption = tostring(i),
            tags = {count = i}
        }
    end

    frame.add{type = "label", caption = "Locomotives in front:"}
    local gaps = frame.add{type = "flow", direction = "horizontal"}
    for caption, style in pairs({["0"] = "compact", ["1"] = "normal", ["2"] = "extra"}) do
        gaps.add{
            type = "button",
            name = "mbrlp-gap-" .. style,
            caption = caption,
            tags = {gap_style = style}
        }.style.maximal_width = 34
    end

    local group_id = storage.stop_to_group[stop.unit_number]
    local group = group_id and storage.groups[group_id]
    frame.add{type = "label", caption = "Station mode:"}
    frame.add{
        type = "switch",
        name = "mbrlp-mode",
        switch_state = (group and group.mode == "unload") and "right" or "left",
        left_label_caption = "Load",
        right_label_caption = "Unload"
    }
end

script.on_event(defines.events.on_gui_opened, function(event)
    if event.gui_type ~= defines.gui_type.entity then return end
    local entity = event.entity
    if entity and entity.valid and entity.type == "train-stop" then
        build_stop_gui(game.players[event.player_index], entity)
    end
end)

script.on_event(defines.events.on_gui_closed, function(event)
    if event.gui_type ~= defines.gui_type.entity then return end
    local gui = game.players[event.player_index].gui.relative
    if gui["mbrlp-frame"] then gui["mbrlp-frame"].destroy() end
end)

local function opened_stop(player)
    local opened = player.opened
    if opened and opened.object_name == "LuaEntity" and opened.type == "train-stop" then
        return opened
    end
end

script.on_event(defines.events.on_gui_click, function(event)
    local element = event.element
    if not (element and element.valid) then return end
    local name = element.name
    local player = game.players[event.player_index]

    if name == "mbrlp-plus" or name == "mbrlp-minus" then
        storage.ui_count = math.max(0, storage.ui_count + (name == "mbrlp-plus" and 1 or -1))
        local stop = opened_stop(player)
        if stop then build_stop_gui(player, stop) end
    elseif name:match("^mbrlp%-count%-") then
        local stop = opened_stop(player)
        if stop then rebuild_silos(stop, element.tags.count) end
    elseif name:match("^mbrlp%-gap%-") then
        local stop = opened_stop(player)
        if stop then storage.gap_styles[stop.unit_number] = element.tags.gap_style end
    end
end)

script.on_event(defines.events.on_gui_switch_state_changed, function(event)
    local element = event.element
    if not (element and element.valid and element.name == "mbrlp-mode") then return end
    local player = game.players[event.player_index]
    local stop = opened_stop(player)
    if not stop then return end

    local group = group_for_stop(stop)
    set_group_mode(group, element.switch_state == "right" and "unload" or "load")
    if not pool_inventory(group).is_empty() then
        player.print("Note: the shared pool still contains items; they now follow the new mode.")
    end
end)
