// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity >=0.8.28;

import { SystemCall } from "deployment/SystemCall.s.sol";
import { console } from "forge-std/console.sol";

import { __LocalSetupSystem } from "systems/__LocalSetupSystem.sol";
import { _DistributeItemSystem } from "systems/_DistributeItemSystem.sol";

// dev utility: give a wallet's account kamis (from the gacha pool) and MUSU,
// creating the account first when a name is passed.
// Usage: stack.sh seed [owner] [--kamis n] [--musu n] [--register name --operator addr]
contract SeedPlayer is SystemCall {
  uint32 constant MUSU_INDEX = 1;

  function run(
    uint256 deployerPriv,
    address worldAddr,
    address owner,
    address operator,
    string memory name,
    uint256 kamis,
    uint256 musu
  ) external {
    _setUp(worldAddr);
    __LocalSetupSystem local = __LocalSetupSystem(_getSysAddr("system.local.setup"));

    // accounts are keyed by the owner address (see LibAccount.getByOwner)
    bool registered = _getStringComp("component.type.entity").has(uint256(uint160(owner)));
    if (!registered && bytes(name).length == 0) {
      console.log(
        "skipped %s: no account (register in the client, then seed again)",
        owner
      );
      return;
    }

    vm.startBroadcast(deployerPriv);
    if (!registered) local.createAccount(owner, operator, name);
    if (kamis > 0) local.giveKamis(owner, kamis);
    if (musu > 0) {
      address[] memory owners = new address[](1);
      owners[0] = owner;
      uint256[] memory amts = new uint256[](1);
      amts[0] = musu;
      _DistributeItemSystem(_getSysAddr("system.distribute.item")).executeTyped(
        owners,
        MUSU_INDEX,
        amts
      );
    }
    vm.stopBroadcast();

    if (!registered) console.log("created account '%s' for %s", name, owner);
    console.log("seeded %s: %d kamis, %d MUSU", owner, kamis, musu);
  }
}
