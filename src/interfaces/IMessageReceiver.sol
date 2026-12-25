// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Implement this to receive messages. ALWAYS check msg.sender == your gateway,
///         and check srcChainId / srcSender against an allowlist.
interface IMessageReceiver {
    function onCrossChainMessage(uint256 srcChainId, address srcSender, bytes calldata data) external;
}
