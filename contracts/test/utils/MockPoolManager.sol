// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @dev Minimal PoolManager stand-in for LoyaltyHook unit tests. Implements
///      just enough ERC-6909 surface for CurrencySettler.take(..., true)
///      (mint) and LoyaltyHook._payout (transfer): balances are tracked per
///      (holder, id) so tests can assert real claim movement. Everything
///      else about the manager is irrelevant to the hook's accounting and
///      exercised for real in the Deployers-based integration test.
contract MockPoolManager {
    mapping(address => mapping(uint256 => uint256)) public balanceOf;

    function mint(address to, uint256 id, uint256 amount) external {
        balanceOf[to][id] += amount;
    }

    function transfer(address to, uint256 id, uint256 amount) external returns (bool) {
        balanceOf[msg.sender][id] -= amount;
        balanceOf[to][id] += amount;
        return true;
    }
}
