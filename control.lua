-- Modern Bulk Rail Loaders: Pooled
--
-- Each station has one hidden "pool" container that owns all items. Every
-- visible silo is a proxy-container window onto that pool, so contents are
-- shared by construction and can never get unbalanced between wagons.
-- Wire ONE silo (any of them) to a circuit network to read the true station
-- total; wiring more than one multiplies the reading.

local SILO_NAME = "mbrlp-silo"
local POOL_NAME = "mbrlp-pool"
local INSERTER_NAME = "mbrlp-invisible-inserter"

local WAGON_SPACING = 7 -- distance between wagon centres
local MODE_TAG = "mbrlp_mode" -- blueprint tag carrying a silo's station mode

local silo_share = settings.startup["mbrlp-silo-capacity"].value
local max_silos = settings.startup["mbrlp-max-silos"].value

-- How far down the track from its stop the last silo of a station can sit
-- (the longest panel layout leaves two wagon slots for locomotives).
local MAX_REACH = (max_silos + 2) * WAGON_SPACING + 3

local function init_storage()
    storage.groups = storage.groups or {}                 -- group id (pool unit_number) -> group
    storage.stop_to_group = storage.stop_to_group or {}   -- train stop unit_number -> group id
    storage.silo_to_group = storage.silo_to_group or {}   -- silo unit_number -> group id
    storage.silo_inserters = storage.silo_inserters or {} -- silo unit_number -> cybersyn helper inserter
    storage.silo_sprites = storage.silo_sprites or {}     -- silo unit_number -> {LuaRenderObject}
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
-- Silo visuals (mode-dependent: silo above the wagon / grate under it)
-- ---------------------------------------------------------------------------

local function destroy_silo_sprites(unit_number)
    local sprites = storage.silo_sprites[unit_number]
    if sprites then
        for _, obj in pairs(sprites) do
            if obj.valid then obj.destroy() end
        end
    end
    storage.silo_sprites[unit_number] = nil
end

local function redraw_silo(group, silo)
    destroy_silo_sprites(silo.unit_number)
    local sprites = {}
    if group.mode == "unload" then
        sprites[1] = rendering.draw_sprite{
            sprite = group.vertical and "mbrlp-unloader-vertical" or "mbrlp-unloader-horizontal",
            target = silo,
            surface = silo.surface,
            render_layer = "ground-patch-higher2" -- covers the ties, under the rail metal
        }
    else
        sprites[1] = rendering.draw_sprite{
            sprite = group.vertical and "mbrlp-loader-vertical" or "mbrlp-loader-horizontal",
            target = silo,
            surface = silo.surface,
            render_layer = "higher-object-above" -- hopper structure straddles the wagon
        }
    end
    storage.silo_sprites[silo.unit_number] = sprites
end

local function redraw_group(group)
    for _, silo in pairs(group.silos) do
        if silo.valid then redraw_silo(group, silo) end
    end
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

    silo.proxy_target_entity = group.pool
    silo.proxy_target_inventory = defines.inventory.chest
    group.silos[silo.unit_number] = silo
    storage.silo_to_group[silo.unit_number] = group.id
    update_pool_bar(group)
    redraw_silo(group, silo)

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
    destroy_silo_sprites(unit_number)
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

local function clear_silo_ghosts(stop)
    local radius = 93
    local ghosts = stop.surface.find_entities_filtered{
        name = "entity-ghost",
        ghost_name = SILO_NAME,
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

-- Distance along the track from a stop to a position on the stop's own
-- track, within reach of its silos; nil for any other position.
local function track_offset(stop, position)
    local layout = RAIL_LAYOUT[stop.direction]
    if not layout then return end
    local dx = position.x - (stop.position.x + layout.lateral.x)
    local dy = position.y - (stop.position.y + layout.lateral.y)
    local along = dx * layout.axis.x + dy * layout.axis.y
    local across = dx * layout.axis.y - dy * layout.axis.x
    if math.abs(across) < 1 and along > 0 and along <= MAX_REACH then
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

-- ---------------------------------------------------------------------------
-- Silo ghosts
-- ---------------------------------------------------------------------------

-- Silos have no recipe: every silo is placed by script for free. Ghosts
-- (from the station panel or from blueprints) are revived by script as soon
-- as they sit on a rail of a train stop's track and nothing is in the way;
-- a ghost built before its stop waits for it.

local function has_rail(surface, position)
    return #surface.find_entities_filtered{
        type = "straight-rail", position = position, radius = 1, limit = 1
    } > 0
end

local function is_silo_ghost(entity)
    return entity.name == "entity-ghost" and entity.ghost_name == SILO_NAME
end

-- Silo ghosts waiting to be revived, by unit number. Created on first use
-- with every silo ghost already in the game, so saves from before ghost
-- tracking pick up their ghosts too.
local function silo_ghosts()
    if not storage.silo_ghosts then
        storage.silo_ghosts = {}
        for _, surface in pairs(game.surfaces) do
            for _, ghost in pairs(surface.find_entities_filtered{name = "entity-ghost", ghost_name = SILO_NAME}) do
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
        elseif has_rail(ghost.surface, ghost.position) and stop_for_silo(ghost) then
            -- raise_revive hands the ghost's tags to the build handler, which
            -- attaches the new silo to its station
            local _, silo = ghost.revive{raise_revive = true}
            if silo then ghosts[unit_number] = nil end
        end
    end
end

script.on_configuration_changed(function()
    init_storage()
    for _, inserter in pairs(storage.silo_inserters) do
        if inserter.valid then inserter.disabled_by_script = true end
    end
    -- pick up changed sprites and render layers on existing stations
    for _, group in pairs(storage.groups) do
        redraw_group(group)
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
        offsets[i] = slot * WAGON_SPACING + 3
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
                name = SILO_NAME, position = position, force = stop.force
            }
            attach_silo(silo, group)
            placed = placed + 1
        else
            local ghost = stop.surface.create_entity{
                name = "entity-ghost", inner_name = SILO_NAME,
                position = position, force = stop.force, expires = false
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
-- A silo built from a blueprint carries its station's mode in its tags; it
-- sets the mode of a station that has no silos yet.
local function auto_attach(silo, tags)
    local stop = stop_for_silo(silo)
    if not stop then
        silo.destroy()
        return
    end
    local group = group_for_stop(stop)
    local mode = tags and tags[MODE_TAG]
    if (mode == "load" or mode == "unload") and not next(group.silos) then
        group.mode = mode
    end
    attach_silo(silo, group)
    -- the station panel refreshes after placing silos; do the same here
    cybersyn_refresh(stop)
end

script.on_event({
    defines.events.on_built_entity,
    defines.events.on_robot_built_entity,
    defines.events.script_raised_built,
    defines.events.script_raised_revive
}, function(event)
    local entity = event.entity
    if not (entity and entity.valid) then return end
    if entity.name == SILO_NAME then
        auto_attach(entity, event.tags)
    elseif is_silo_ghost(entity) then
        track_ghost(entity)
    end
end)

script.on_event({
    defines.events.on_entity_died,
    defines.events.on_player_mined_entity,
    defines.events.on_robot_mined_entity
}, function(event)
    local entity = event.entity
    if entity.name == SILO_NAME then
        detach_silo(entity.unit_number)
    elseif entity.type == "train-stop" then
        local group_id = storage.stop_to_group[entity.unit_number]
        storage.stop_to_group[entity.unit_number] = nil
        local group = group_id and storage.groups[group_id]
        if group then group.stop = nil end
    end
end)

-- ---------------------------------------------------------------------------
-- Blueprints and copy-paste
-- ---------------------------------------------------------------------------

local function group_of_silo(silo)
    local group_id = storage.silo_to_group[silo.unit_number]
    return group_id and storage.groups[group_id]
end

local function blueprint_being_set_up(event, player)
    if event.record and event.record.valid then return event.record end
    for _, stack in pairs{event.stack, player.blueprint_to_setup, player.cursor_stack} do
        if stack and stack.valid_for_read and stack.is_blueprint then return stack end
    end
end

-- Store each silo's station mode in the blueprint, so a pasted unloading
-- station comes up unloading.
script.on_event(defines.events.on_player_setup_blueprint, function(event)
    local player = game.players[event.player_index]
    local blueprint = blueprint_being_set_up(event, player)
    if not blueprint then return end
    for index, entity in pairs(event.mapping.get()) do
        if entity.valid then
            local mode
            if entity.name == SILO_NAME then
                local group = group_of_silo(entity)
                mode = group and group.mode
            elseif is_silo_ghost(entity) then
                mode = entity.tags and entity.tags[MODE_TAG]
            end
            if mode then blueprint.set_blueprint_entity_tag(index, MODE_TAG, mode) end
        end
    end
end)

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
    if group.mode ~= mode then
        group.mode = mode
        redraw_group(group)
    end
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
    group.mode = element.switch_state == "right" and "unload" or "load"
    redraw_group(group)
    if not pool_inventory(group).is_empty() then
        player.print("Note: the shared pool still contains items; they now follow the new mode.")
    end
end)
