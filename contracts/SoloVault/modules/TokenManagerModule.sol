// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "../interfaces/ITokenManager.sol";
import "../interfaces/IAccessControl.sol";

interface ISoloVault {
    function accessControlModule() external view returns (address);
}

/**
 * @title TokenManagerModule
 * @dev Module for managing supported tokens whitelist in the FinSys system
 * @notice This contract maintains a list of approved tokens for system operations
 */
contract TokenManagerModule is ITokenManager {
    // State variables
    mapping(address => bool) private _supportedTokens;
    address[] private _tokenList;
    
    // Manager contract address (only manager can make changes)
    address public manager;

    // Custom errors
    error OnlyManager(address caller);
    error OnlyAdmin(address caller);
    error TokenAlreadySupported(address token);
    error TokenNotSupported(address token);
    error InvalidTokenAddress(address token);
    error TokenNotContract(address token);

    /**
     * @dev Constructor sets the manager contract
     * @param _manager Address of the SoloVault contract
     */
    constructor(address _manager) {
        if (_manager == address(0)) revert InvalidTokenAddress(_manager);
        manager = _manager;
    }

    // Modifiers
    modifier onlyManager() {
        if (msg.sender != manager) {
            revert OnlyManager(msg.sender);
        }
        _;
    }

    modifier onlyAdmin() {
        // Admin check through manager
        if (manager == address(0)) {
            revert OnlyAdmin(msg.sender);
        }
        address accessControlModule = ISoloVault(manager).accessControlModule();
        if (accessControlModule == address(0) || !IAccessControl(accessControlModule).isAdmin(msg.sender)) {
            revert OnlyAdmin(msg.sender);
        }
        _;
    }

    modifier validToken(address token) {
        if (token == address(0)) {
            revert InvalidTokenAddress(token);
        }
        
        // Check if address is a contract
        uint256 codeSize;
        assembly {
            codeSize := extcodesize(token)
        }
        if (codeSize == 0) {
            revert TokenNotContract(token);
        }
        _;
    }

    // Manager functions

    /**
     * @dev Add a token to the supported tokens list
     * @param token Address of the token to add
     * @notice Only the manager contract can call this function
     */
    function addSupportedToken(address token) external override onlyManager validToken(token) {
        if (_supportedTokens[token]) {
            revert TokenAlreadySupported(token);
        }

        // Verify it's a valid ERC20 token by checking if it has required functions
        try IERC20Metadata(token).decimals() returns (uint8) {
            // Token has decimals function, likely valid ERC20
        } catch {
            revert TokenNotContract(token);
        }

        _supportedTokens[token] = true;
        _tokenList.push(token);
        
        emit TokenAdded(token);
    }

    /**
     * @dev Remove a token from the supported tokens list
     * @param token Address of the token to remove
     * @notice Only the manager contract can call this function
     */
    function removeSupportedToken(address token) external override onlyManager {
        if (!_supportedTokens[token]) {
            revert TokenNotSupported(token);
        }

        _supportedTokens[token] = false;
        
        // Remove from array
        for (uint256 i = 0; i < _tokenList.length; i++) {
            if (_tokenList[i] == token) {
                _tokenList[i] = _tokenList[_tokenList.length - 1];
                _tokenList.pop();
                break;
            }
        }
        
        emit TokenRemoved(token);
    }

    /**
     * @dev Update manager contract address (only admin)
     * @param _newManager Address of new manager contract
     */
    function setManager(address _newManager) external onlyAdmin {
        if (_newManager == address(0)) revert InvalidTokenAddress(_newManager);
        manager = _newManager;
    }

    // View functions

    /**
     * @dev Get all supported tokens
     * @return Array of supported token addresses
     */
    function getSupportedTokens() external view override returns (address[] memory) {
        // Create a new array with only active tokens
        uint256 activeCount = 0;
        for (uint256 i = 0; i < _tokenList.length; i++) {
            if (_supportedTokens[_tokenList[i]]) {
                activeCount++;
            }
        }

        address[] memory activeTokens = new address[](activeCount);
        uint256 index = 0;
        for (uint256 i = 0; i < _tokenList.length; i++) {
            if (_supportedTokens[_tokenList[i]]) {
                activeTokens[index] = _tokenList[i];
                index++;
            }
        }

        return activeTokens;
    }

    /**
     * @dev Check if a token is supported
     * @param token Address of the token to check
     * @return True if token is supported, false otherwise
     */
    function isTokenSupported(address token) external view override returns (bool) {
        return _supportedTokens[token];
    }

    /**
     * @dev Get the count of supported tokens
     * @return Number of supported tokens
     */
    function getSupportedTokensCount() external view override returns (uint256) {
        uint256 count = 0;
        for (uint256 i = 0; i < _tokenList.length; i++) {
            if (_supportedTokens[_tokenList[i]]) {
                count++;
            }
        }
        return count;
    }

    /**
     * @dev Get token information for a supported token
     * @param token Address of the token
     * @return name Token name
     * @return symbol Token symbol
     * @return decimals Token decimals
     * @return isSupported Whether token is supported
     */
    function getTokenInfo(address token) external view returns (
        string memory name,
        string memory symbol,
        uint8 decimals,
        bool isSupported
    ) {
        isSupported = _supportedTokens[token];
        
        if (isSupported) {
            try IERC20Metadata(token).name() returns (string memory _name) {
                name = _name;
            } catch {
                name = "Unknown";
            }
            
            try IERC20Metadata(token).symbol() returns (string memory _symbol) {
                symbol = _symbol;
            } catch {
                symbol = "UNK";
            }
            
            try IERC20Metadata(token).decimals() returns (uint8 _decimals) {
                decimals = _decimals;
            } catch {
                decimals = 18; // Default to 18 decimals
            }
        }
    }

    /**
     * @dev Batch check multiple tokens
     * @param tokens Array of token addresses to check
     * @return supported Array of boolean values indicating support status
     */
    function batchCheckSupported(address[] calldata tokens) external view returns (bool[] memory supported) {
        supported = new bool[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            supported[i] = _supportedTokens[tokens[i]];
        }
    }

    /**
     * @dev Get paginated list of supported tokens
     * @param offset Starting index
     * @param limit Maximum number of tokens to return
     * @return tokens Array of token addresses
     * @return total Total number of supported tokens
     */
    function getSupportedTokensPaginated(uint256 offset, uint256 limit) 
        external 
        view 
        returns (address[] memory tokens, uint256 total) 
    {
        address[] memory allTokens = this.getSupportedTokens();
        total = allTokens.length;
        
        if (offset >= total) {
            return (new address[](0), total);
        }
        
        uint256 end = offset + limit;
        if (end > total) {
            end = total;
        }
        
        tokens = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            tokens[i - offset] = allTokens[i];
        }
    }

    /**
     * @dev Emergency function to clean up removed tokens from array
     * @notice This function optimizes the storage by removing gaps in the token list
     */
    function cleanupTokenList() external onlyManager {
        uint256 writeIndex = 0;
        for (uint256 readIndex = 0; readIndex < _tokenList.length; readIndex++) {
            if (_supportedTokens[_tokenList[readIndex]]) {
                if (writeIndex != readIndex) {
                    _tokenList[writeIndex] = _tokenList[readIndex];
                }
                writeIndex++;
            }
        }
        
        // Resize array to remove empty slots
        while (_tokenList.length > writeIndex) {
            _tokenList.pop();
        }
    }
}
