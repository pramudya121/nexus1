// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Minimal ERC20 interface (tanpa OpenZeppelin)
interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address owner) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title SimpleStakeFull
/// @notice Staking 1 token + reward distribution. No OpenZeppelin. Solidity 0.8.30
contract SimpleStakeFull {
    IERC20 public immutable token;          // token yang di-stake
    uint256 public immutable UNIQUE;        // untuk membuat bytecode unik

    // owner
    address public owner;

    // staking data
    uint256 public totalSupply;             // total staked
    mapping(address => uint256) public balanceOf;

    // reward distribution (per-second)
    uint256 public rewardPerTokenStored;
    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;

    uint256 public rewardRate;              // reward per second
    uint256 public lastUpdateTime;
    uint256 public periodFinish;            // timestamp reward berakhir
    uint256 public rewardsDuration = 7 days; // default durasi (owner dapat ubah)

    // reentrancy guard
    bool private _locked;

    // events
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardAdded(uint256 reward);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event RewardsDurationUpdated(uint256 newDuration);
    event RescueERC20(address token, address to, uint256 amount);

    // --- modifiers ---
    modifier onlyOwner() {
        require(msg.sender == owner, "only-owner");
        _;
    }

    modifier nonReentrant() {
        require(!_locked, "reentrant");
        _locked = true;
        _;
        _locked = false;
    }

    modifier updateReward(address account) {
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
        if (account != address(0)) {
            rewards[account] = earned(account);
            userRewardPerTokenPaid[account] = rewardPerTokenStored;
        }
        _;
    }

    constructor(address _token, uint256 _unique) {
        require(_token != address(0), "token-zero");
        token = IERC20(_token);
        UNIQUE = _unique;
        owner = msg.sender;
        lastUpdateTime = block.timestamp;
    }

    // ========== reward math ==========
    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    /// @notice reward per token scaled by 1e18
    function rewardPerToken() public view returns (uint256) {
        if (totalSupply == 0) {
            return rewardPerTokenStored;
        }
        uint256 timeDelta = lastTimeRewardApplicable() - lastUpdateTime;
        // rewardRate is per-second; scale by 1e18 for precision
        return rewardPerTokenStored + (timeDelta * rewardRate * 1e18) / totalSupply;
    }

    /// @notice earned rewards for account
    function earned(address account) public view returns (uint256) {
        return (balanceOf[account] * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + rewards[account];
    }

    // ========== user actions ==========
    /// @notice Stake token (must approve first)
    function stake(uint256 amount) external nonReentrant updateReward(msg.sender) {
        require(amount > 0, "amount-zero");
        // transferFrom user => contract
        bool ok = token.transferFrom(msg.sender, address(this), amount);
        require(ok, "transferFrom-failed");

        totalSupply += amount;
        balanceOf[msg.sender] += amount;

        emit Staked(msg.sender, amount);
    }

    /// @notice Withdraw staked tokens (unstake)
    function withdraw(uint256 amount) public nonReentrant updateReward(msg.sender) {
        require(amount > 0, "amount-zero");
        uint256 bal = balanceOf[msg.sender];
        require(bal >= amount, "insufficient-balance");

        balanceOf[msg.sender] = bal - amount;
        totalSupply -= amount;

        bool ok = token.transfer(msg.sender, amount);
        require(ok, "transfer-failed");

        emit Withdrawn(msg.sender, amount);
    }

    /// @notice Claim accumulated rewards (rewards are paid in same token)
    function getReward() public nonReentrant updateReward(msg.sender) {
        uint256 reward = rewards[msg.sender];
        if (reward > 0) {
            rewards[msg.sender] = 0;
            // pay reward from contract
            bool ok = token.transfer(msg.sender, reward);
            require(ok, "reward-transfer-failed");
            emit RewardPaid(msg.sender, reward);
        }
    }

    /// @notice Withdraw all + claim reward
    function exit() external {
        withdraw(balanceOf[msg.sender]);
        getReward();
    }

    // ========== owner actions (reward configuration) ==========
    /// @notice Owner funds reward pool and starts new reward period
    /// @param reward total reward amount to distribute over `rewardsDuration`
    function notifyRewardAmount(uint256 reward) external onlyOwner updateReward(address(0)) {
        require(reward > 0, "reward-zero");

        // If previous period not finished, we add leftover to new reward
        if (block.timestamp >= periodFinish) {
            rewardRate = reward / rewardsDuration;
        } else {
            uint256 remaining = periodFinish - block.timestamp;
            uint256 leftover = remaining * rewardRate;
            rewardRate = (reward + leftover) / rewardsDuration;
        }

        // basic safety: ensure contract has enough token to pay (not enforced strictly; owner must fund)
        periodFinish = block.timestamp + rewardsDuration;
        lastUpdateTime = block.timestamp;

        emit RewardAdded(reward);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(block.timestamp > periodFinish, "period-not-finished");
        require(_rewardsDuration > 0, "duration-zero");
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    // ========== owner utilities ==========
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero-owner");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    /// @notice Rescue ERC20 tokens accidentally sent here. Cannot rescue staking token while users have stakes.
    function rescueERC20(address erc20, address to, uint256 amount) external onlyOwner {
        require(to != address(0), "zero-to");
        require(amount > 0, "amount-zero");
        if (erc20 == address(token)) {
            // only allow rescuing staking token if no one has staked (totalSupply==0)
            require(totalSupply == 0, "cannot-rescue-staking-token");
        }
        bool ok = IERC20(erc20).transfer(to, amount);
        require(ok, "rescue-transfer-failed");
        emit RescueERC20(erc20, to, amount);
    }

    // ========== view helpers ==========
    function earnedView(address account) external view returns (uint256) {
        return earned(account);
    }

    function rewardsRemaining() external view returns (uint256) {
        // approximate amount of tokens owed for future rewards (rewardRate * remaining)
        if (block.timestamp >= periodFinish) return 0;
        return (periodFinish - block.timestamp) * rewardRate;
    }

    // ========== fallback / receive ==========
    receive() external payable {
        revert("no-eth");
    }
}
