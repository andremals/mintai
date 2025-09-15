// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
  MintAndTransferETH + rSBNB receipt token + simple bridge relayer model

  - sWBNB2: synthetic ERC20 (decimals = 18) minted by contract and held in contract
  - rSBNB: transferable receipt ERC20 (decimals = 18) minted by contract to represent user claim
  - On receive(): contract mints sWBNB2 -> contract, mints rSBNB -> sender, internalBalance[sender] += amount
  - withdrawFromInternal(amount): burns rSBNB from user, transfers sWBNB2 from contract to user, reduces internalBalance
  - bridgeBurnReceipt(destChainId, destRecipient, amount): burns rSBNB and emits BridgeBurnRequested for relayers
  - bridgeMintReceipt(to, srcChainId, srcTx, amount): only registered relayers can call; mints rSBNB on this chain (with replay protection)
*/

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address who) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function decimals() external view returns (uint8);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/* Minimal receipt ERC20 with owner-only mint/burn */
contract rSBNB {
    string public name = "Receipt sBNB";
    string public symbol = "rSBNB";
    uint8  public decimals = 18;
    uint256 public totalSupply;
    address public owner;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed ownerAddr, address indexed spender, uint256 value);
    event OwnerSet(address indexed owner);

    modifier onlyOwner() {
        require(msg.sender == owner, "rSBNB: onlyOwner");
        _;
    }

    constructor() {
        owner = msg.sender; // deployer (expected to be main contract)
        emit OwnerSet(owner);
    }

    function setOwner(address newOwner) external onlyOwner {
        require(newOwner != address(0), "owner=0");
        owner = newOwner;
        emit OwnerSet(newOwner);
    }

    function _mint(address to, uint256 amount) internal {
        require(to != address(0), "mint to 0");
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(from != address(0), "burn from 0");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "burn > balance");
        balanceOf[from] = bal - amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    /* exposed onlyOwner wrappers so main contract (owner) can mint/burn */
    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyOwner {
        _burn(from, amount);
    }

    /* ERC20 basics so receipts are transferable */
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(to != address(0), "to0");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "insufficient");
        balanceOf[from] = bal - amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/* Chainlink price feed interface (only what we need) */
interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (
        uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
    );
}

/* Optional swap router simplified interface (kept for admin approvals if needed) */
interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24  fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/* =================== Main contract =================== */
contract MintAndTransferETHWithReceiptsAndBridge {
    string public name = "Synthetic Wrapped BNB v2";
    string public symbol = "sWBNB2";
    uint8  public constant DECIMALS = 18;

    /* ERC20 storage for sWBNB2 (synthetic token) */
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    /* internal bookkeeping: user -> internal synthetic balance (units = 18 decimals) */
    mapping(address => uint256) public internalBalance;

    /* receipt token contract (rSBNB) */
    rSBNB public receiptToken;

    /* owner & relayer */
    address public owner;
    mapping(address => bool) public isBridgeRelayer;

    /* simple replay protection for bridge mints */
    mapping(bytes32 => bool) private _bridgeProcessed;

    /* price feed for oracle usage (optional) */
    AggregatorV3Interface public priceFeedETHUSD;

    /* governance / params */
    uint256 public scaleFactor = 100000; // example scale factor (tunable)
    event OwnerSet(address indexed owner);
    modifier onlyOwner() { require(msg.sender == owner, "only owner"); _; }
    modifier onlyRelayer() { require(isBridgeRelayer[msg.sender], "not relayer"); _; }

    /* events */
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed ownerAddr, address indexed spender, uint256 value);
    event ETHDeposited(address indexed from, uint256 amountWei, uint256 mintedSynthetic);
    event InternalMinted(address indexed to, uint256 amount);
    event InternalBurned(address indexed from, uint256 amount);
    event ReceiptMinted(address indexed to, uint256 amount);
    event ReceiptBurned(address indexed from, uint256 amount);
    event BridgeBurnRequested(address indexed from, uint16 destChainId, bytes destRecipient, uint256 amount, uint256 ts);
    event BridgeMinted(address indexed to, uint16 srcChainId, bytes srcTxOrSender, uint256 amount, uint256 ts);
    event RelayerAdded(address indexed relayer);
    event RelayerRemoved(address indexed relayer);

    /* reentrancy simple guard */
    bool private _entered;

    modifier nonReentrant() {
        require(!_entered, "reentrant");
        _entered = true;
        _;
        _entered = false;
    }

    constructor(address _priceFeedETHUSD, uint256 initialReceiptCapMint) {
        owner = msg.sender;
        priceFeedETHUSD = AggregatorV3Interface(_priceFeedETHUSD);

        // deploy a new rSBNB instance; its owner will be THIS contract (deployer)
        receiptToken = new rSBNB();
        // Now make sure receipt token owner is this contract (it already is since constructor runs in context of this creation)
        // optionally mint a small initial receipt supply to owner for bootstrap (if desired)
        if (initialReceiptCapMint > 0) {
            // mint sWBNB2 to contract and rSBNB to owner as example bootstrap (not required)
            _mint(address(this), initialReceiptCapMint);
            receiptToken.mint(owner, initialReceiptCapMint);
        }

        emit OwnerSet(owner);
    }

    /* ----------------- ERC20 (sWBNB2) basic functions ----------------- */
    function _mint(address to, uint256 amount) internal {
        require(to != address(0), "mint to 0");
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(from != address(0), "burn from 0");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "burn > bal");
        balanceOf[from] = bal - amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(to != address(0), "to0");
        uint256 bal = balanceOf[from];
        require(bal >= amount, "insufficient");
        balanceOf[from] = bal - amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    /* ----------------- ETH receive => mint synthetic held by contract + receipt to user ----------------- */
    receive() external payable nonReentrant {
        require(msg.value > 0, "no ETH");
        // compute minted synthetic amount from eth via scaleFactor (simple linear scale)
        uint256 minted = msg.value * scaleFactor; // units: sWBNB2 at 18 decimals
        // create synthetic tokens into contract's balance
        _mint(address(this), minted);

        // increase user's internal balance and mint receipt token 1:1 to user
        internalBalance[msg.sender] += minted;
        receiptToken.mint(msg.sender, minted);

        emit ETHDeposited(msg.sender, msg.value, minted);
        emit InternalMinted(msg.sender, minted);
        emit ReceiptMinted(msg.sender, minted);
    }

    /* ----------------- wrap existing sWBNB2 by transferring tokens to contract -> mint receipt ----------------- */
    /// user approves this contract to pull sWBNB2 then calls depositToInternal(amount)
    function depositToInternal(uint256 amount) external nonReentrant {
        require(amount > 0, "amount>0");
        // user must transfer sWBNB2 to contract; sWBNB2 is this contract's own token,
        // so user must call transfer(this, amount) externally — but we provide a helper style:
        // Here we implement a pull pattern: user must first approve this contract for sWBNB2 allowance.
        // Because sWBNB2 is native to this contract, the ERC20 allowance logic requires that caller had allowance from 'msg.sender' to this contract.
        // We'll check and then move balances directly.
        uint256 allowed = allowance[msg.sender][address(this)];
        require(allowed >= amount, "approve sWBNB2 to contract");
        // decrease allowance then move tokens
        allowance[msg.sender][address(this)] = allowed - amount;
        // move sWBNB2 from user to contract
        uint256 bal = balanceOf[msg.sender];
        require(bal >= amount, "insufficient sWBNB2");
        balanceOf[msg.sender] = bal - amount;
        balanceOf[address(this)] += amount;
        emit Transfer(msg.sender, address(this), amount);

        // update internal ledger and mint receipt to user
        internalBalance[msg.sender] += amount;
        receiptToken.mint(msg.sender, amount);

        emit InternalMinted(msg.sender, amount);
        emit ReceiptMinted(msg.sender, amount);
    }

    /* ----------------- withdraw internal (burn receipt -> transfer sWBNB2) ----------------- */
    function withdrawFromInternal(uint256 amount) external nonReentrant {
        require(amount > 0, "amount>0");
        // ensure user has receipts
        require(receiptToken.balanceOf(msg.sender) >= amount, "insufficient receipts");
        // ensure contract has sWBNB2 to give
        require(balanceOf[address(this)] >= amount, "contract lacks synthetic tokens");

        // burn receipt from user via receipt contract's burn (only main contract can call)
        // But receiptToken.burn requires onlyOwner (main contract), so we call receiptToken.burn(user, amount)
        // That will only succeed because this contract is the owner of rSBNB.
        receiptToken.burn(msg.sender, amount);
        emit ReceiptBurned(msg.sender, amount);

        // reduce internal ledger
        uint256 ibal = internalBalance[msg.sender];
        if (ibal >= amount) internalBalance[msg.sender] = ibal - amount;
        else internalBalance[msg.sender] = 0;

        // transfer sWBNB2 from contract to user
        balanceOf[address(this)] -= amount;
        balanceOf[msg.sender] += amount;
        emit Transfer(address(this), msg.sender, amount);

        emit InternalBurned(msg.sender, amount);
    }

    /* ----------------- bridge: burn receipt locally and emit event for relayer ----------------- */
    function bridgeBurnReceipt(uint16 destChainId, bytes calldata destRecipient, uint256 amount) external nonReentrant {
        require(amount > 0, "amount>0");
        require(receiptToken.balanceOf(msg.sender) >= amount, "insufficient receipt balance");
        // burn user's receipts
        receiptToken.burn(msg.sender, amount);
        emit ReceiptBurned(msg.sender, amount);

        emit BridgeBurnRequested(msg.sender, destChainId, destRecipient, amount, block.timestamp);
    }

    /* ----------------- bridge relayer mint: only registered relayers can mint receipts on this chain
       - srcChainId + srcTxOrSender must be unique to avoid replays
    */
    function bridgeMintReceipt(address to, uint16 srcChainId, bytes calldata srcTxOrSender, uint256 amount) external onlyRelayer nonReentrant {
        require(to != address(0), "to0");
        require(amount > 0, "amount>0");
        bytes32 key = keccak256(abi.encodePacked(srcChainId, srcTxOrSender));
        require(!_bridgeProcessed[key], "already processed");
        _bridgeProcessed[key] = true;

        // mint receipt tokens to 'to' (relayer mints receipts to recipient)
        receiptToken.mint(to, amount);
        // optionally increase internalBalance on this chain to mirror receipts (depends on design)
        internalBalance[to] += amount;

        emit BridgeMinted(to, srcChainId, srcTxOrSender, amount, block.timestamp);
        emit ReceiptMinted(to, amount);
        emit InternalMinted(to, amount);
    }

    /* ----------------- relayer management ----------------- */
    function addBridgeRelayer(address relayer) external onlyOwner {
        require(relayer != address(0), "relayer=0");
        isBridgeRelayer[relayer] = true;
        emit RelayerAdded(relayer);
    }
    function removeBridgeRelayer(address relayer) external onlyOwner {
        isBridgeRelayer[relayer] = false;
        emit RelayerRemoved(relayer);
    }

    /* ----------------- owner helpers ----------------- */
    function setOwner(address newOwner) external onlyOwner {
        require(newOwner != address(0), "owner=0");
        owner = newOwner;
        emit OwnerSet(newOwner);
    }

    function setScaleFactor(uint256 sf) external onlyOwner {
        require(sf > 0, "sf>0");
        scaleFactor = sf;
    }

    function setPriceFeed(address pf) external onlyOwner {
        priceFeedETHUSD = AggregatorV3Interface(pf);
    }

    /* ----------------- simple getters ----------------- */
    function viewInternalUSD(address who, uint256 usdRateTimes100) external view returns (uint256 internalTokens, uint256 usdScaled) {
        // usdRateTimes100 is a convenience param (e.g. 88000 for $880.00 with 2 decimals) to avoid extra oracle dependency here
        internalTokens = internalBalance[who];
        // usdScaled is (internalTokens * usdRateTimes100) / 10**DECIMALS
        usdScaled = (internalTokens * usdRateTimes100) / (10 ** DECIMALS);
    }

    /* ----------------- permit synthetic transfer by owner (optional) ----------------- */
    // convenience function: owner can withdraw sWBNB2 (synthetic) from contract
    function ownerWithdrawSynthetic(address to, uint256 amount) external onlyOwner nonReentrant {
        require(to != address(0), "to0");
        require(balanceOf[address(this)] >= amount, "contract insufficient");
        balanceOf[address(this)] -= amount;
        balanceOf[to] += amount;
        emit Transfer(address(this), to, amount);
    }

    /* ----------------- internal helpers ----------------- */
    function _uintToString(uint v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint j = v; uint len;
        while (j != 0) { len++; j /= 10; }
        bytes memory b = new bytes(len);
        uint k = len; j = v;
        while (j != 0) { k--; b[k] = bytes1(uint8(48 + j % 10)); j /= 10; }
        return string(b);
    }
}


 

    
    
