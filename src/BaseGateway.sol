// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IMessageReceiver} from "./interfaces/IMessageReceiver.sol";
import {RateLimiter} from "./libraries/RateLimiter.sol";

/// @notice Chain-agnostic logic: message ids, replay protection, rate limits, retries, admin.
///         Child contracts only implement transport and transport authentication.
abstract contract BaseGateway {
    using RateLimiter for RateLimiter.Bucket;

    enum Status {
        None,
        Executed,
        Failed,
        Cancelled
    }

    struct Message {
        uint256 nonce;
        address sender;
        address target;
        uint256 executionGas;
        bytes data;
    }

    uint256 public constant MAX_DATA_LENGTH = 4096;
    uint256 public constant MIN_EXECUTION_GAS = 30_000;
    uint256 public constant MAX_EXECUTION_GAS = 2_000_000;
    uint256 private constant POST_CALL_GAS = 40_000;

    uint256 public immutable remoteChainId;
    address public remoteGateway;

    address public owner;
    address public pendingOwner;
    address public guardian;
    bool public paused;

    uint256 public nextNonce;
    mapping(bytes32 => Status) public messageStatus;

    RateLimiter.Config public outboundConfig;
    RateLimiter.Config public inboundConfig;
    RateLimiter.Config public senderConfig;
    RateLimiter.Bucket private _outbound;
    RateLimiter.Bucket private _inbound;
    mapping(address => RateLimiter.Bucket) private _senders;

    event MessageSent(bytes32 indexed messageId, uint256 transportId, Message message);
    event MessageExecuted(bytes32 indexed messageId);
    event MessageFailed(bytes32 indexed messageId);
    event MessageCancelled(bytes32 indexed messageId);
    event RemoteGatewaySet(address gateway);
    event RateLimitsSet(RateLimiter.Config outbound, RateLimiter.Config inbound, RateLimiter.Config perSender);
    event PausedSet(bool paused);
    event GuardianSet(address guardian);
    event OwnershipTransferStarted(address indexed pendingOwner);
    event OwnershipTransferred(address indexed owner);

    error Unauthorized();
    error ZeroAddress();
    error AlreadySet();
    error NotConfigured();
    error Paused();
    error DataTooLong();
    error InvalidExecutionGas();
    error AlreadyProcessed(bytes32 messageId);
    error NotFailed(bytes32 messageId);
    error InsufficientGas();
    error ExecutionFailed(bytes32 messageId);

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert Paused();
        _;
    }

    constructor(address owner_, uint256 remoteChainId_) {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        remoteChainId = remoteChainId_;
    }

    // ---------------------------------------------------------------- admin

    /// @notice Set once. To change the peer, deploy a new pair (protects in-flight messages).
    function setRemoteGateway(address gateway) external onlyOwner {
        if (gateway == address(0)) revert ZeroAddress();
        if (remoteGateway != address(0)) revert AlreadySet();
        remoteGateway = gateway;
        emit RemoteGatewaySet(gateway);
    }

    function setRateLimits(
        RateLimiter.Config calldata outbound,
        RateLimiter.Config calldata inbound,
        RateLimiter.Config calldata perSender
    ) external onlyOwner {
        RateLimiter.validate(outbound);
        RateLimiter.validate(inbound);
        RateLimiter.validate(perSender);
        _outbound.sync(outboundConfig);
        _inbound.sync(inboundConfig);
        outboundConfig = outbound;
        inboundConfig = inbound;
        senderConfig = perSender;
        emit RateLimitsSet(outbound, inbound, perSender);
    }

    function setGuardian(address guardian_) external onlyOwner {
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    /// @notice Guardian or owner can pause; only the owner can unpause.
    function pause() external {
        if (msg.sender != owner && msg.sender != guardian) revert Unauthorized();
        paused = true;
        emit PausedSet(true);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit PausedSet(false);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        owner = msg.sender;
        delete pendingOwner;
        emit OwnershipTransferred(msg.sender);
    }

    // ---------------------------------------------------------------- views

    function outboundAvailable() external view returns (uint256) {
        return _outbound.available(outboundConfig) / RateLimiter.SCALE;
    }

    function inboundAvailable() external view returns (uint256) {
        return _inbound.available(inboundConfig) / RateLimiter.SCALE;
    }

    function senderAvailable(address sender) external view returns (uint256) {
        return _senders[sender].available(senderConfig) / RateLimiter.SCALE;
    }

    /// @notice Id of a message travelling from the remote chain to this one.
    function inboundMessageId(Message calldata m) public view returns (bytes32) {
        return _messageId(remoteChainId, remoteGateway, block.chainid, address(this), m);
    }

    function _messageId(uint256 srcChain, address src, uint256 dstChain, address dst, Message memory m)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(srcChain, src, dstChain, dst, m));
    }

    // ---------------------------------------------------------------- send

    function _prepare(address target, uint256 executionGas, bytes calldata data)
        internal
        whenNotPaused
        returns (Message memory m, bytes32 id)
    {
        if (remoteGateway == address(0)) revert NotConfigured();
        if (target == address(0)) revert ZeroAddress();
        if (data.length > MAX_DATA_LENGTH) revert DataTooLong();
        if (executionGas < MIN_EXECUTION_GAS || executionGas > MAX_EXECUTION_GAS) revert InvalidExecutionGas();

        _outbound.consume(outboundConfig);
        _senders[msg.sender].consume(senderConfig);

        m = Message(nextNonce++, msg.sender, target, executionGas, data);
        id = _messageId(block.chainid, address(this), remoteChainId, remoteGateway, m);
    }

    // ---------------------------------------------------------------- receive

    /// @dev Caller MUST have authenticated the transport first.
    function _receive(Message calldata m) internal whenNotPaused {
        bytes32 id = inboundMessageId(m);
        if (messageStatus[id] != Status.None) revert AlreadyProcessed(id);
        _inbound.consume(inboundConfig);
        messageStatus[id] = Status.Executed; // effects before interaction

        if (_execute(m)) {
            emit MessageExecuted(id);
        } else {
            messageStatus[id] = Status.Failed;
            emit MessageFailed(id);
        }
    }

    /// @notice Anyone can retry a failed message. Its contents are fixed by the id.
    function retryMessage(Message calldata m) external whenNotPaused {
        bytes32 id = inboundMessageId(m);
        if (messageStatus[id] != Status.Failed) revert NotFailed(id);
        messageStatus[id] = Status.Executed;
        if (!_execute(m)) revert ExecutionFailed(id);
        emit MessageExecuted(id);
    }

    function cancelMessage(Message calldata m) external onlyOwner {
        bytes32 id = inboundMessageId(m);
        if (messageStatus[id] != Status.Failed) revert NotFailed(id);
        messageStatus[id] = Status.Cancelled;
        emit MessageCancelled(id);
    }

    function _execute(Message calldata m) private returns (bool ok) {
        address target = m.target;
        if (target.code.length == 0) return false;

        uint256 gasForCall = m.executionGas;
        bytes memory payload = abi.encodeCall(IMessageReceiver.onCrossChainMessage, (remoteChainId, m.sender, m.data));

        // Stops a relayer from forcing a failure by supplying too little gas (EIP-150 63/64 rule).
        if (gasleft() < gasForCall * 64 / 63 + POST_CALL_GAS) revert InsufficientGas();

        // Assembly so that return data is never copied (no return bombs).
        assembly ("memory-safe") {
            ok := call(gasForCall, target, 0, add(payload, 32), mload(payload), 0, 0)
        }
    }
}
