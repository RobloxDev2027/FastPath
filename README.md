# FastPath v0.2.6

Buffer-backed, weighted A* pathfinding for Roblox Luau.

## Installation

Place FastPath, Network, FastBuffer and NetStream in ReplicatedStorage. Place NavigationServer in ServerScriptService and NavigationTest in StarterGui.

Network v0.2.4 is required for the navigation example. Renderer and GridRenderer are optional visualization modules.

## Features

- Eight-direction weighted grid search with diagonal corner checks.
- Compact obstacle bitset and reusable search buffers.
- Time-budgeted asynchronous searches, cancellation and revision tracking.
- Cardinal cost 1.0 and diagonal cost 1.4.

## Limitations

Flat maps only. Smoothing is bounded greedy, not a globally shortest continuous route. Roblox Studio runtime validation remains pending.

## Dependencies

- [FastBuffer](https://github.com/RobloxDev2027/FastBuffer)
- [NetStream](https://github.com/RobloxDev2027/NetStream)
