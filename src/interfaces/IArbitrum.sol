// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev Minimal subsets of the Arbitrum Nitro interfaces.
interface IInbox {
    function createRetryableTicket(
        address to,
        uint256 l2CallValue,
        uint256 maxSubmissionCost,
        address excessFeeRefundAddress,
        address callValueRefundAddress,
        uint256 gasLimit,
        uint256 maxFeePerGas,
        bytes calldata data
    ) external payable returns (uint256);

    function calculateRetryableSubmissionFee(uint256 dataLength, uint256 baseFee) external view returns (uint256);
}

interface IBridge {
    function activeOutbox() external view returns (address);
}

interface IOutbox {
    function l2ToL1Sender() external view returns (address);
}

interface IArbSys {
    function sendTxToL1(address destination, bytes calldata data) external payable returns (uint256);
}
