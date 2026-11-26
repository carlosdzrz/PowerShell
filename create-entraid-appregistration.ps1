<#
.SYNOPSIS
    Creates or updates an Entra ID application for app-only Zero Trust Assessment and Maester.

.DESCRIPTION
    Validates 47 Microsoft Graph application     permissions, including Maester
    default read-only requirements (not optional preview, privileged or mail scopes),
    and four workload grants:
    Exchange Online and Exchange Online Protection: Exchange.ManageAsApp;
    SharePoint: Sites.FullControl.All; Rights Management: Application.Read.All.
    Resolves enabled application roles from each API's tenant service principal.
    Grants admin consent and assigns Global Reader and Security Reader to the
    assessment service principal at tenant scope. No client secret is created.
    SharePoint full control is NOT read-only: it permits changes and deletion
    throughout SharePoint. Exchange.ManageAsApp is constrained by effective roles.
    Does not grant Content.SuperUser, enable AIP, or assign roles to users.
    Prompts before writes; use -WhatIf to inspect the plan without changing resources.

    By default, creates a single-tenant application and service principal.
    Creates an RSA certificate in the current user's personal store and registers its public key
    on the application for app-only authentication. Exports the public CER and a
    JSON connection summary; optionally exports a password-protected private PFX.
    Prints ready-to-copy app-only connection and verification commands on completion.
    No new delegated permissions are configured.

    With ExistingClientId and CertificateThumbprint, updates the existing application
    in the connected tenant. Preserves all existing permissions, consent, roles,
    certificates and secrets, adding only missing permissions and role assignments.
    Does not create/export a certificate or create another app or service principal.
    The selected certificate must have a private key in the current user's personal store, be
    valid, and already be registered on the application.

    With ExistingClientId and NewCertificate, updates the existing application the
    same way, and also creates a new RSA certificate in the current user's personal store, exports
    the public CER (and optional PFX) and adds its public key to the application.
    Existing certificates and secrets are preserved; nothing is rotated or removed.

    Requires an existing Microsoft Graph connection. For an interactive connection:
      Connect-MgGraph -TenantId "<tenant-id>" -Scopes "Application.ReadWrite.All","AppRoleAssignment.ReadWrite.All","RoleManagement.ReadWrite.Directory" -UseDeviceCode -ContextScope Process
    These delegated scopes authorize the administrator running this script, NOT the
    created application. Use a Privileged Role Administrator or Global Administrator
    account to consent to Microsoft Graph application permissions.

    These grants do not guarantee every assessment check: licenses, AIP activation,
    custom workload RBAC and cmdlet support still need service-level validation.
    Interactive assessment tools still require their own user roles.

    Azure Reader is assigned only when AzureScope is explicitly supplied. Requires
    Az.Accounts and Az.Resources, an existing Azure connection to the same tenant,
    and authority to assign roles at those scopes. No Azure sign-in is initiated.
    Without AzureScope, Azure RBAC is left unchanged.

    In create mode, each execution creates a NEW application even if its name exists.
    On failure, the script stops and reports created object IDs for manual inspection.
    It does not delete partially created resources or automatically repeat writes.

    Supports Windows and macOS with PowerShell 7. Windows create/export mode also
    requires the PKI module. On macOS, certificates are stored in the user's login
    keychain via the .NET CurrentUser/My store; PFX export requires PowerShell 7.3
    or newer to create the file with owner-only permissions.
    On Windows, new certificates use an exportable RSA CSP key compatible with Exchange CBA.
    Existing certificates are not replaced; an existing CNG key may not support
    Exchange CBA even when Microsoft Graph authentication succeeds.
    Exchange CBA compatibility on macOS depends on the Exchange Online module.
    The certificate remains installed for the current user. To connect from another
    machine or user, export the PFX and import it into that user's personal store.
    A CER alone cannot authenticate.
    Protect the PFX file and its password as credentials.

.PARAMETER AppName
    Display name for the new application.

.PARAMETER ExistingClientId
    Client/application ID of the app to update in the currently connected tenant.
    Requires CertificateThumbprint or NewCertificate. Does not create an app or
    remove existing credentials.

.PARAMETER CertificateThumbprint
    Existing registered certificate in the current user's personal store, used in update mode.

.PARAMETER NewCertificate
    In update mode, creates a new certificate and adds it to the existing application
    instead of using CertificateThumbprint. Existing certificates are kept.

.PARAMETER AzureScope
    Explicit subscription or resource-group resource IDs at which to assign Reader.
    Omit to leave Azure RBAC unchanged. Requires an existing Azure admin connection.

.PARAMETER CertificateValidityYears
    Certificate validity in years. Defaults to two.

.PARAMETER CertificateOutputPath
    Directory for the public CER, connection summary and optional private PFX.

.PARAMETER ExportPfx
    Export the private key to a password-protected PFX for use on another machine.

.PARAMETER PfxPassword
    SecureString password for the optional PFX. Prompted securely if omitted.
    Requires ExportPfx.

.EXAMPLE
    $result = .\create-entraid-appregistration.ps1 -AppName "Security-Assessment"
    Disconnect-MgGraph
    Connect-MgGraph -TenantId $result.TenantId -ClientId $result.ClientId -CertificateThumbprint $result.CertificateThumbprint -ContextScope Process -NoWelcome

.EXAMPLE
    $result = .\create-entraid-appregistration.ps1 -AppName "Security-Assessment" -CertificateOutputPath "C:\temp\Assessment\Certificates" -ExportPfx
    # Prompts for a PFX password. The JSON summary contains no passwords or secrets.

.EXAMPLE
    .\create-entraid-appregistration.ps1 -ExistingClientId "<client-id>" -CertificateThumbprint "<certificate-thumbprint>" -WhatIf
    # Remove -WhatIf to apply after reviewing the plan. Preserves existing credentials.

.EXAMPLE
    $result = .\create-entraid-appregistration.ps1 -ExistingClientId "<client-id>" -NewCertificate -ExportPfx
    # Adds a new certificate to the existing app (keeping current ones) and prints the connection commands.

.EXAMPLE
    .\create-entraid-appregistration.ps1 -AppName "Security-Assessment" -AzureScope "/subscriptions/<subscription-id>"

.EXAMPLE
    $result = ./create-entraid-appregistration.ps1 -AppName "Security-Assessment" -ExportPfx
    # macOS: the certificate is stored in the current user's login keychain.

.LINK
    https://learn.microsoft.com/powershell/exchange/app-only-auth-powershell-v2
.LINK
    https://learn.microsoft.com/sharepoint/dev/sp-add-ins/sharepoint-admin-apis-authentication-and-authorization
.LINK
    https://learn.microsoft.com/powershell/module/aipservice/connect-aipservice
#>

#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Applications

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Create')]
param(
    [Parameter(ParameterSetName = 'Create')]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('\S')]
    [string]$AppName = "Security-Assessment",

    [Parameter(Mandatory, ParameterSetName = 'Update')]
    [Parameter(Mandatory, ParameterSetName = 'UpdateNewCertificate')]
    [guid]$ExistingClientId,

    [Parameter(Mandatory, ParameterSetName = 'Update')]
    [ValidatePattern('^[a-fA-F0-9]{40}$')]
    [string]$CertificateThumbprint,

    [Parameter(Mandatory, ParameterSetName = 'UpdateNewCertificate')]
    [switch]$NewCertificate,

    [Parameter()]
    [ValidatePattern('(?i)^/subscriptions/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}(/resourceGroups/[^/]+)?$')]
    [string[]]$AzureScope = @(),

    [Parameter(ParameterSetName = 'Create')]
    [Parameter(ParameterSetName = 'UpdateNewCertificate')]
    [ValidateRange(1, 10)]
    [int]$CertificateValidityYears = 2,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$CertificateOutputPath = $(if ($PSVersionTable.PSVersion.Major -ge 6 -and $IsMacOS) {
        Join-Path $HOME 'Assessment/Certificates'
    } else {
        "C:\temp\Assessment\Certificates"
    }),

    [Parameter(ParameterSetName = 'Create')]
    [Parameter(ParameterSetName = 'UpdateNewCertificate')]
    [switch]$ExportPfx,

    [Parameter(ParameterSetName = 'Create')]
    [Parameter(ParameterSetName = 'UpdateNewCertificate')]
    [Security.SecureString]$PfxPassword
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

#region Parameter validation
# Mode: Create (new app + certificate), Update (existing app + registered certificate)
# or UpdateNewCertificate (existing app + new certificate added to it).
$mode = $PSCmdlet.ParameterSetName
$isUpdate = $mode -ne 'Create'
$createsCertificate = $mode -ne 'Update'
$isMac = $PSVersionTable.PSVersion.Major -ge 6 -and $IsMacOS
$isWindowsPlatform = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
if (-not $isWindowsPlatform -and -not $isMac) {
    throw 'This script supports Windows and macOS only.'
}
if ($isUpdate -and $ExistingClientId -eq [guid]::Empty) {
    throw "ExistingClientId must not be an empty GUID."
}
if ($PfxPassword -and -not $ExportPfx) {
    throw "Use -ExportPfx when supplying -PfxPassword."
}
if ($isMac -and $ExportPfx -and $PSVersionTable.PSVersion -lt [version]'7.3') {
    throw 'PFX export on macOS requires PowerShell 7.3 or newer to create the file with owner-only permissions.'
}
if ($createsCertificate -and $isWindowsPlatform) {
    foreach ($commandName in @('New-SelfSignedCertificate', 'Export-Certificate', 'Export-PfxCertificate')) {
        if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
            throw "Required command '$commandName' is unavailable. Run on Windows with the PKI module installed."
        }
    }
}
#endregion

#region Helper functions
# Case-insensitive set used for O(1) lookups of permissions, consents and role assignments.
function New-AssessmentKeySet {
    param([string[]]$Keys = @())

    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($key in $Keys) {
        if ($key) { [void]$set.Add($key) }
    }
    return , $set
}

# Keys in the form "resourceAppId|Type|permissionId" for requiredResourceAccess entries.
function Get-AssessmentPermissionKey {
    param([object[]]$Resources)

    foreach ($resource in $Resources) {
        foreach ($permission in $resource.ResourceAccess) {
            '{0}|{1}|{2}' -f $resource.ResourceAppId, $permission.Type, $permission.Id
        }
    }
}

# Union of existing and required requiredResourceAccess entries, without duplicates.
function Merge-AssessmentResourceAccess {
    param([object[]]$Existing, [object[]]$Required)

    $resources = [ordered]@{}
    $seen = New-AssessmentKeySet
    foreach ($resource in @($Existing) + @($Required)) {
        if ($null -eq $resource) { continue }
        $resourceId = [string]$resource.ResourceAppId
        if (-not $resources.Contains($resourceId)) {
            $resources[$resourceId] = [System.Collections.Generic.List[hashtable]]::new()
        }
        foreach ($permission in $resource.ResourceAccess) {
            if ($seen.Add(('{0}|{1}|{2}' -f $resourceId, $permission.Type, $permission.Id))) {
                $resources[$resourceId].Add(@{ Id = $permission.Id; Type = $permission.Type })
            }
        }
    }
    foreach ($resourceId in $resources.Keys) {
        @{ ResourceAppId = $resourceId; ResourceAccess = $resources[$resourceId].ToArray() }
    }
}

# Keys "resourceId|appRoleId" for the service principal's granted application permissions.
function Get-AssessmentConsentKeySet {
    param([string]$ServicePrincipalId)

    $assignments = @(Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $ServicePrincipalId -All -ErrorAction Stop)
    New-AssessmentKeySet @($assignments | ForEach-Object { "$($_.ResourceId)|$($_.AppRoleId)" })
}

# Keys "roleDefinitionId|directoryScopeId" for the service principal's directory roles.
function Get-AssessmentDirectoryRoleKeySet {
    param([string]$ServicePrincipalId)

    $assignments = @(Get-AssessmentGraphCollection "roleManagement/directory/roleAssignments?`$filter=principalId eq '$ServicePrincipalId'")
    New-AssessmentKeySet @($assignments | ForEach-Object { "$($_.roleDefinitionId)|$($_.directoryScopeId)" })
}

# GET with automatic @odata.nextLink paging.
function Get-AssessmentGraphCollection {
    param([string]$RelativeUri)

    $uri = "$graphEndpoint/v1.0/$RelativeUri"
    do {
        $response = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject -ErrorAction Stop
        $response.value
        $nextLink = $response.PSObject.Properties['@odata.nextLink']
        $uri = if ($nextLink) { $nextLink.Value } else { $null }
    } while ($uri)
}

function Get-AssessmentAzureReaderAssignment {
    param([string]$PrincipalId, [string]$Scope)

    Get-AzRoleAssignment -ObjectId $PrincipalId -Scope $Scope -RoleDefinitionId $azureReaderRoleId -ErrorAction Stop |
        Where-Object {
            # A role on a child resource does not authorize the requested parent.
            $_.Scope -eq $Scope -or
            $Scope.StartsWith("$($_.Scope.TrimEnd('/'))/", [System.StringComparison]::OrdinalIgnoreCase)
        }
}

function Get-AssessmentMacCertificate {
    param([string]$Thumbprint)

    $store = [System.Security.Cryptography.X509Certificates.X509Store]::new(
        'My', [System.Security.Cryptography.X509Certificates.StoreLocation]::CurrentUser)
    try {
        $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
        $matches = $store.Certificates.Find(
            [System.Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint, $Thumbprint, $false)
        if ($matches.Count -ne 1) {
            throw "Expected one certificate with thumbprint '$Thumbprint' in the current user's personal store; found $($matches.Count)."
        }
        return $matches[0]
    }
    finally {
        $store.Close()
    }
}
#endregion

#region Required permissions and roles
$permissionNames = @(
    "AccessReview.Read.All"
    "Application.Read.All"
    "AttackSimulation.Read.All"
    "CopilotPackages.Read.All"
    "CustomSecAttributeAssignment.Read.All"
    "Directory.Read.All"
    "Policy.Read.All"
    "PrivilegedAccess.Read.AzureADGroup"
    "PrivilegedEligibilitySchedule.Read.AzureADGroup"
    "RoleManagement.Read.Directory"
    "RoleManagementPolicy.Read.AzureADGroup"
    "User.Read.All"
    "AuditLog.Read.All"
    "CrossTenantInformation.ReadBasic.All"
    "DeviceManagementApps.Read.All"
    "DeviceManagementConfiguration.Read.All"
    "DeviceManagementManagedDevices.Read.All"
    "DeviceManagementRBAC.Read.All"
    "DeviceManagementServiceConfig.Read.All"
    "DirectoryRecommendations.Read.All"
    "EntitlementManagement.Read.All"
    "IdentityRiskEvent.Read.All"
    "IdentityRiskyUser.Read.All"
    "IdentityRiskyServicePrincipal.Read.All"
    "LifecycleWorkflows-Workflow.Read.All"
    "NetworkAccess.Read.All"
    "OnPremDirectorySynchronization.Read.All"
    "OrgSettings-AppsAndServices.Read.All"
    "OrgSettings-Forms.Read.All"
    "Policy.Read.ConditionalAccess"
    "Policy.Read.PermissionGrant"
    "PrivilegedAccess.Read.AzureAD"
    "PrivilegedAssignmentSchedule.Read.AzureADGroup"
    "Reports.Read.All"
    "ReportSettings.Read.All"
    "RoleEligibilitySchedule.Read.Directory"
    "RoleManagement.Read.All"
    "RoleManagementAlert.Read.Directory"
    "SecurityAlert.Read.All"
    "SecurityEvents.Read.All"
    "SecurityIdentitiesHealth.Read.All"
    "SecurityIdentitiesSensors.Read.All"
    "SecurityIncident.Read.All"
    "SharePointTenantSettings.Read.All"
    "ThreatHunting.Read.All"
    "UserAuthenticationMethod.Read.All"
    "GroupMember.Read.All"
) | Sort-Object -Unique

$apis = @(
    @{ Name = 'Microsoft Graph'; AppId = '00000003-0000-0000-c000-000000000000'; Permissions = $permissionNames }
    @{ Name = 'Exchange Online'; AppId = '00000002-0000-0ff1-ce00-000000000000'; Permissions = @('Exchange.ManageAsApp') }
    @{ Name = 'Exchange Online Protection'; AppId = '00000007-0000-0ff1-ce00-000000000000'; Permissions = @('Exchange.ManageAsApp') }
    @{ Name = 'SharePoint'; AppId = '00000003-0000-0ff1-ce00-000000000000'; Permissions = @('Sites.FullControl.All') }
    @{ Name = 'Rights Management'; AppId = '00000012-0000-0000-c000-000000000000'; Permissions = @('Application.Read.All') }
)

$directoryRoles = @(
    @{ Name = 'Global Reader'; TemplateId = 'f2ef992c-3afb-46b9-b7cf-a126ee74c451' }
    @{ Name = 'Security Reader'; TemplateId = '5d6b6bb7-de71-4623-b4af-96380a352509' }
)
$azureReaderRoleId = 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
#endregion

#region Preflight: administrator Graph connection
$context = Get-MgContext
if (-not $context -or -not $context.TenantId) {
    throw 'Connect-MgGraph in the target tenant with Application.ReadWrite.All, AppRoleAssignment.ReadWrite.All and RoleManagement.ReadWrite.Directory first.'
}
$requiredSetupScopes = @('Application.ReadWrite.All', 'AppRoleAssignment.ReadWrite.All', 'RoleManagement.ReadWrite.Directory')
$missingSetupScopes = @($requiredSetupScopes | Where-Object { $_ -notin $context.Scopes })
if ($missingSetupScopes.Count -gt 0) {
    throw "Provisioning connection is missing permissions: $($missingSetupScopes -join ', '). Reconnect as an authorized administrator; do not use the assessment app."
}
$graphEndpoint = (Get-MgEnvironment -Name $context.Environment -ErrorAction Stop).GraphEndpoint.TrimEnd('/')
#endregion

#region Preflight: resolve API application roles and directory roles
# Each permission must map to exactly one enabled application role on the API's tenant service principal.
$resolvedPermissions = @()
$invalidPermissions = @()
foreach ($api in $apis) {
    $resourcePrincipals = @(Get-MgServicePrincipal -Filter "appId eq '$($api.AppId)'" -Property Id, AppId, AppRoles -ErrorAction Stop)
    if ($resourcePrincipals.Count -ne 1) {
        throw "Expected one $($api.Name) resource service principal; found $($resourcePrincipals.Count). Check service availability/licensing. No provisioning writes performed."
    }
    $rolesByValue = @($resourcePrincipals[0].AppRoles | Where-Object {
        $_.AllowedMemberTypes -contains 'Application' -and $_.IsEnabled
    }) | Group-Object -Property Value -AsHashTable -AsString
    if (-not $rolesByValue) { $rolesByValue = @{} }
    foreach ($permissionName in $api.Permissions) {
        $roles = @($rolesByValue[$permissionName] | Where-Object { $null -ne $_ })
        if ($roles.Count -ne 1) {
            $invalidPermissions += "$($api.Name)/$permissionName"
            continue
        }
        $resolvedPermissions += [PSCustomObject]@{
            Api = $api.Name
            ResourceAppId = $api.AppId
            ResourceId = $resourcePrincipals[0].Id
            Id = $roles[0].Id
            Value = $permissionName
        }
    }
}
if ($invalidPermissions.Count -gt 0) {
    throw "Permissions not available as unique, enabled APPLICATION roles: $($invalidPermissions -join ', '). No provisioning writes performed."
}

foreach ($role in $directoryRoles) {
    $definitions = @(Get-AssessmentGraphCollection "roleManagement/directory/roleDefinitions?`$filter=templateId eq '$($role.TemplateId)'")
    if ($definitions.Count -ne 1 -or -not $definitions[0].isEnabled) {
        throw "Cannot resolve enabled directory role '$($role.Name)'. No provisioning writes performed."
    }
    $role.DefinitionId = $definitions[0].id
}
#endregion

#region Preflight: load existing application (update modes)
$app = $null
$sp = $null
$certificate = $null
$existingResources = @()
$existingKeyCredentials = @()
$originalCertificateIds = @()
$grantedConsentKeys = New-AssessmentKeySet
$grantedDirectoryRoleKeys = New-AssessmentKeySet
if ($isUpdate) {
    $apps = @(Get-MgApplication -Filter "appId eq '$ExistingClientId'" -Property Id, AppId, DisplayName, RequiredResourceAccess, KeyCredentials -ErrorAction Stop)
    $principals = @(Get-MgServicePrincipal -Filter "appId eq '$ExistingClientId'" -Property Id, AppId -ErrorAction Stop)
    if ($apps.Count -ne 1 -or $principals.Count -ne 1) {
        throw "Expected one existing app and service principal for '$ExistingClientId' in tenant '$($context.TenantId)'. No writes performed."
    }
    $app = $apps[0]
    $sp = $principals[0]
    if ($NewCertificate) {
        # PATCH replaces the whole keyCredentials collection; Graph returns key data only on a single-object $select.
        $appWithKeys = Get-MgApplication -ApplicationId $app.Id -Property KeyCredentials -ErrorAction Stop
        $existingKeyCredentials = @($appWithKeys.KeyCredentials | Where-Object { $null -ne $_ } | ForEach-Object {
            if (-not $_.Key) {
                throw "Cannot read public key data of existing credential '$($_.KeyId)' on app '$ExistingClientId'. No writes performed."
            }
            @{
                Type = $_.Type
                Usage = $_.Usage
                Key = $_.Key
                DisplayName = $_.DisplayName
                StartDateTime = $_.StartDateTime
                EndDateTime = $_.EndDateTime
                KeyId = $_.KeyId
                CustomKeyIdentifier = $_.CustomKeyIdentifier
            }
        })
    }
    else {
        # The supplied certificate must be usable locally and already registered on the app.
        $certificate = if ($isMac) {
            Get-AssessmentMacCertificate -Thumbprint $CertificateThumbprint
        } else {
            Get-Item -LiteralPath "Cert:\CurrentUser\My\$CertificateThumbprint" -ErrorAction Stop
        }
        $now = Get-Date
        if (-not $certificate.HasPrivateKey -or $certificate.NotBefore -gt $now -or $certificate.NotAfter -le $now) {
            throw 'The existing certificate must have a private key and be currently valid. No writes performed.'
        }
        $certificateHash = [Convert]::ToBase64String($certificate.GetCertHash())
        $matchingCertificates = @($app.KeyCredentials | Where-Object {
            $_.Type -eq 'AsymmetricX509Cert' -and $_.Usage -eq 'Verify' -and
            $_.StartDateTime -le $now -and $_.EndDateTime -gt $now -and
            $_.CustomKeyIdentifier -and [Convert]::ToBase64String($_.CustomKeyIdentifier) -eq $certificateHash
        })
        if ($matchingCertificates.Count -eq 0) {
            throw "Certificate '$CertificateThumbprint' is not registered and valid on app '$ExistingClientId'. No writes performed."
        }
    }
    $originalCertificateIds = @($app.KeyCredentials | ForEach-Object { $_.KeyId })
    $existingResources = @($app.RequiredResourceAccess | Where-Object { $null -ne $_ })
    $grantedConsentKeys = Get-AssessmentConsentKeySet -ServicePrincipalId $sp.Id
    $grantedDirectoryRoleKeys = Get-AssessmentDirectoryRoleKeySet -ServicePrincipalId $sp.Id
}
#endregion

#region Preflight: build requiredResourceAccess
# In update modes, existing permissions are preserved and only missing ones are added.
$requiredResources = @($apis | ForEach-Object {
    $apiId = $_.AppId
    @{
        ResourceAppId = $apiId
        ResourceAccess = @($resolvedPermissions | Where-Object { $_.ResourceAppId -eq $apiId } | ForEach-Object {
            @{ Id = $_.Id; Type = 'Role' }
        })
    }
})
$requiredResourceAccess = @(Merge-AssessmentResourceAccess -Existing $existingResources -Required $requiredResources)
$expectedPermissionKeys = @(Get-AssessmentPermissionKey $requiredResourceAccess)
$existingPermissionKeySet = New-AssessmentKeySet @(Get-AssessmentPermissionKey $existingResources)
$needsPermissionUpdate = @($expectedPermissionKeys | Where-Object { -not $existingPermissionKeySet.Contains($_) }).Count -gt 0
#endregion

#region Preflight: Azure RBAC (only when AzureScope is supplied)
$azureScopes = @($AzureScope | Sort-Object -Unique)
if ($azureScopes.Count -gt 0) {
    foreach ($commandName in @('Get-AzContext', 'Get-AzSubscription', 'Get-AzRoleAssignment', 'New-AzRoleAssignment')) {
        if (-not (Get-Command $commandName -ErrorAction SilentlyContinue)) {
            throw "AzureScope requires '$commandName'. Install/import Az.Accounts and Az.Resources and connect as an authorized Azure administrator first."
        }
    }
    $azureContext = Get-AzContext -ErrorAction Stop
    if (-not $azureContext -or $azureContext.Tenant.Id -ne $context.TenantId) {
        throw 'AzureScope requires an existing Azure connection to the same tenant as Microsoft Graph.'
    }
    foreach ($subscriptionId in @($azureScopes | ForEach-Object { $_.Split('/')[2] } | Sort-Object -Unique)) {
        $subscription = @(Get-AzSubscription -SubscriptionId $subscriptionId -TenantId $context.TenantId -ErrorAction Stop)
        if ($subscription.Count -ne 1) {
            throw "Cannot resolve subscription '$subscriptionId' in the connected tenant. No provisioning writes performed."
        }
    }
}
#endregion

#region Plan summary and confirmation (-WhatIf / -Confirm)
Write-Host "Target tenant: $($context.TenantId)"
$target = if ($isUpdate) { "$($app.DisplayName) ($ExistingClientId)" } else { $AppName }
Write-Host "Target application: $target"
foreach ($api in $apis) {
    Write-Host "$($api.Name): $($api.Permissions -join ', ')"
}
Write-Warning 'SharePoint Sites.FullControl.All grants tenant-wide write/delete access, not just read access.'
Write-Host 'Directory roles: Global Reader and Security Reader (tenant scope).'
if ($azureScopes.Count -eq 0) {
    Write-Host 'Azure RBAC: unchanged (no AzureScope supplied).'
}
else {
    Write-Host "Azure Reader scopes: $($azureScopes -join ', ')"
}
if ($mode -eq 'UpdateNewCertificate') {
    Write-Host "Certificate: create a new one and add it to the app ($($originalCertificateIds.Count) existing certificate(s) kept)."
}
$action = switch ($mode) {
    'Update' { 'Add missing API consent and roles, preserving existing credentials and access' }
    'UpdateNewCertificate' { 'Add a new certificate, missing API consent and roles, preserving existing credentials and access' }
    default { 'Create app, certificate, API consent and roles' }
}
if (-not $PSCmdlet.ShouldProcess("$target in tenant $($context.TenantId)", $action)) {
    return
}
#endregion

$cerPath = $null
$pfxPath = $null
try {
    #region Output directory
    $null = New-Item -Path $CertificateOutputPath -ItemType Directory -Force -Confirm:$false -ErrorAction Stop
    $outputDirectory = (Resolve-Path -LiteralPath $CertificateOutputPath -ErrorAction Stop).ProviderPath
    $filePrefix = "assessment-$([guid]::NewGuid().ToString('N'))"
    $summaryPath = Join-Path -Path $outputDirectory -ChildPath "$filePrefix-summary.json"
    #endregion

    #region Certificate creation and export (Create / UpdateNewCertificate)
    if ($createsCertificate) {
        $certificateName = if ($isUpdate) { $app.DisplayName } else { $AppName }
        if ($ExportPfx -and -not $PfxPassword) {
            $PfxPassword = Read-Host "Enter password for the private PFX export" -AsSecureString
        }
        if ($ExportPfx -and (-not $PfxPassword -or $PfxPassword.Length -eq 0)) {
            throw 'A non-empty password is required for PFX export.'
        }
        $cerPath = Join-Path -Path $outputDirectory -ChildPath "$filePrefix.cer"
        if ($isMac) {
            $rsa = [System.Security.Cryptography.RSA]::Create(2048)
            try {
                $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                    'CN=Entra-Assessment', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                    [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
                $request.CertificateExtensions.Add(
                    [System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
                        [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature, $true))
                $now = [DateTimeOffset]::UtcNow
                $certificate = $request.CreateSelfSigned($now, $now.AddYears($CertificateValidityYears))
                $store = [System.Security.Cryptography.X509Certificates.X509Store]::new(
                    'My', [System.Security.Cryptography.X509Certificates.StoreLocation]::CurrentUser)
                try {
                    $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
                    $store.Add($certificate)
                }
                finally {
                    $store.Close()
                }
            }
            finally {
                $rsa.Dispose()
            }
            Write-Host "Certificate installed in the current user's personal store (macOS keychain): $($certificate.Thumbprint)"
            [System.IO.File]::WriteAllBytes($cerPath, $certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert))
            if ($ExportPfx) {
                $pfxPath = Join-Path -Path $outputDirectory -ChildPath "$filePrefix.pfx"
                $pfxBytes = $certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $PfxPassword)
                $fileOptions = [System.IO.FileStreamOptions]::new()
                $fileOptions.Mode = [System.IO.FileMode]::CreateNew
                $fileOptions.Access = [System.IO.FileAccess]::Write
                $fileOptions.UnixCreateMode = [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite
                $pfxFile = $null
                try {
                    $pfxFile = [System.IO.FileStream]::new($pfxPath, $fileOptions)
                    $pfxFile.Write($pfxBytes, 0, $pfxBytes.Length)
                }
                finally {
                    if ($pfxFile) { $pfxFile.Dispose() }
                    [Array]::Clear($pfxBytes, 0, $pfxBytes.Length)
                }
            }
        }
        else {
            # RSA CSP key (not CNG) so that Exchange Online certificate-based auth also works.
            $certificate = New-SelfSignedCertificate -Subject "CN=Entra-Assessment" `
                -FriendlyName $certificateName -CertStoreLocation "Cert:\CurrentUser\My" `
                -Type Custom -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
                -Provider "Microsoft Enhanced RSA and AES Cryptographic Provider" `
                -KeySpec KeyExchange -KeyUsage DigitalSignature -KeyExportPolicy Exportable `
                -NotAfter (Get-Date).AddYears($CertificateValidityYears) -Confirm:$false -ErrorAction Stop
            Write-Host "Certificate installed in Cert:\CurrentUser\My: $($certificate.Thumbprint)"
            Export-Certificate -Cert $certificate -FilePath $cerPath -Confirm:$false -ErrorAction Stop | Out-Null
            if ($ExportPfx) {
                $pfxPath = Join-Path -Path $outputDirectory -ChildPath "$filePrefix.pfx"
                Export-PfxCertificate -Cert $certificate -FilePath $pfxPath -Password $PfxPassword -Confirm:$false -ErrorAction Stop | Out-Null
            }
        }
        $keyCredential = @{
            Type = "AsymmetricX509Cert"
            Usage = "Verify"
            Key = $certificate.RawData
            DisplayName = "$certificateName-cert"
            StartDateTime = $certificate.NotBefore.ToUniversalTime()
            EndDateTime = $certificate.NotAfter.ToUniversalTime()
            KeyId = [guid]::NewGuid()
            CustomKeyIdentifier = $certificate.GetCertHash()
        }
        $originalCertificateIds += $keyCredential.KeyId
    }
    #endregion

    #region Application and service principal (create or update)
    if (-not $isUpdate) {
        $app = New-MgApplication -DisplayName $AppName -SignInAudience "AzureADMyOrg" -RequiredResourceAccess $requiredResourceAccess -KeyCredentials @($keyCredential) -Confirm:$false -ErrorAction Stop
        if (-not $app -or -not $app.Id -or -not $app.AppId) {
            throw "Application creation did not return the required object and client IDs."
        }
        $sp = New-MgServicePrincipal -AppId $app.AppId -Confirm:$false -ErrorAction Stop
        if (-not $sp -or -not $sp.Id) {
            throw "Service principal creation did not return an object ID."
        }
    }
    else {
        # Single PATCH with only the properties that change.
        $updateParameters = @{}
        if ($needsPermissionUpdate) {
            $updateParameters.RequiredResourceAccess = $requiredResourceAccess
        }
        if ($createsCertificate) {
            $updateParameters.KeyCredentials = @($existingKeyCredentials) + @($keyCredential)
        }
        if ($updateParameters.Count -gt 0) {
            Update-MgApplication -ApplicationId $app.Id @updateParameters -Confirm:$false -ErrorAction Stop
        }
        if ($createsCertificate) {
            Write-Host "New certificate registered on the application: $($certificate.Thumbprint)"
        }
    }
    Write-Host "Application object ID: $($app.Id); client ID: $($app.AppId)"
    Write-Host "Service principal object ID: $($sp.Id)"
    #endregion

    #region Admin consent, directory roles and Azure Reader (only missing ones)
    foreach ($permission in $resolvedPermissions) {
        if (-not $grantedConsentKeys.Contains("$($permission.ResourceId)|$($permission.Id)")) {
            New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $sp.Id -PrincipalId $sp.Id -ResourceId $permission.ResourceId -AppRoleId $permission.Id -Confirm:$false -ErrorAction Stop | Out-Null
            Write-Host "Granted application permission: $($permission.Api)/$($permission.Value)"
        }
    }
    foreach ($role in $directoryRoles) {
        if (-not $grantedDirectoryRoleKeys.Contains("$($role.DefinitionId)|/")) {
            $body = @{
                principalId = $sp.Id
                roleDefinitionId = $role.DefinitionId
                directoryScopeId = '/'
            } | ConvertTo-Json
            Invoke-MgGraphRequest -Method POST -Uri "$graphEndpoint/v1.0/roleManagement/directory/roleAssignments" -Body $body -ContentType 'application/json' -ErrorAction Stop | Out-Null
            Write-Host "Assigned directory role: $($role.Name)"
        }
    }
    foreach ($scope in $azureScopes) {
        if (@(Get-AssessmentAzureReaderAssignment -PrincipalId $sp.Id -Scope $scope).Count -eq 0) {
            New-AzRoleAssignment -ObjectId $sp.Id -ObjectType ServicePrincipal -Scope $scope -RoleDefinitionId $azureReaderRoleId -Confirm:$false -ErrorAction Stop | Out-Null
            Write-Host "Assigned Azure Reader: $scope"
        }
    }
    #endregion

    #region Verification (bounded retries for read-after-write propagation)
    # Re-reads state without repeating writes; only checks that are still failing are re-queried.
    $missingCertificates = $missingConfigured = $missingGranted = $missingDirectoryRoles = $missingAzureScopes = @()
    $pending = @{ App = $true; Consent = $true; DirectoryRoles = $true; Azure = $azureScopes.Count -gt 0 }
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        if ($pending.App) {
            $configuredApp = Get-MgApplication -ApplicationId $app.Id -Property RequiredResourceAccess, KeyCredentials -ErrorAction Stop
            $registeredCertificateIds = New-AssessmentKeySet @($configuredApp.KeyCredentials | ForEach-Object { "$($_.KeyId)" })
            $missingCertificates = @($originalCertificateIds | Where-Object { -not $registeredCertificateIds.Contains("$_") })
            $configuredKeys = New-AssessmentKeySet @(Get-AssessmentPermissionKey $configuredApp.RequiredResourceAccess)
            $missingConfigured = @($expectedPermissionKeys | Where-Object { -not $configuredKeys.Contains($_) })
            $pending.App = ($missingCertificates.Count + $missingConfigured.Count) -gt 0
        }
        if ($pending.Consent) {
            $consentKeys = Get-AssessmentConsentKeySet -ServicePrincipalId $sp.Id
            $missingGranted = @($resolvedPermissions | Where-Object { -not $consentKeys.Contains("$($_.ResourceId)|$($_.Id)") })
            $pending.Consent = $missingGranted.Count -gt 0
        }
        if ($pending.DirectoryRoles) {
            $directoryRoleKeys = Get-AssessmentDirectoryRoleKeySet -ServicePrincipalId $sp.Id
            $missingDirectoryRoles = @($directoryRoles | Where-Object { -not $directoryRoleKeys.Contains("$($_.DefinitionId)|/") })
            $pending.DirectoryRoles = $missingDirectoryRoles.Count -gt 0
        }
        if ($pending.Azure) {
            $missingAzureScopes = @($azureScopes | Where-Object {
                @(Get-AssessmentAzureReaderAssignment -PrincipalId $sp.Id -Scope $_).Count -eq 0
            })
            $pending.Azure = $missingAzureScopes.Count -gt 0
        }
        if ($pending.Values -notcontains $true) {
            break
        }
        if ($attempt -lt 5) {
            Start-Sleep -Seconds 2
        }
    }
    if ($pending.Values -contains $true) {
        throw "Verification failed. Missing certificates: [$($missingCertificates -join ', ')]; configured permissions: [$($missingConfigured -join ', ')]; consent: [$(@($missingGranted | ForEach-Object { "$($_.Api)/$($_.Value)" }) -join ', ')]; directory roles: [$(@($missingDirectoryRoles | ForEach-Object { $_.Name }) -join ', ')]; Azure Reader scopes: [$($missingAzureScopes -join ', ')]."
    }
    #endregion

    #region Connection summary (JSON + console)
    $connectionCommand = "Connect-MgGraph -TenantId '$($context.TenantId)' -ClientId '$($app.AppId)' -CertificateThumbprint '$($certificate.Thumbprint)' -ContextScope Process -NoWelcome"
    $summary = [PSCustomObject]@{
        AppDisplayName = $app.DisplayName
        TenantId = $context.TenantId
        ClientId = $app.AppId
        ApplicationObjectId = $app.Id
        ServicePrincipalId = $sp.Id
        GraphApplicationPermissions = $permissionNames
        RequiredApplicationPermissions = $resolvedPermissions | Select-Object Api, ResourceAppId, ResourceId, Id, Value
        DirectoryRoles = $directoryRoles | ForEach-Object { [PSCustomObject]@{ Name = $_.Name; RoleDefinitionId = $_.DefinitionId; DirectoryScopeId = '/' } }
        AzureReaderScopes = $azureScopes
        Mode = $mode
        CertificateThumbprint = $certificate.Thumbprint
        CertificateExpiresOn = $certificate.NotAfter
        CertificateStoreLocation = if ($isMac) { 'CurrentUser/My (macOS keychain)' } else { 'Cert:\CurrentUser\My' }
        CertificateCerPath = $cerPath
        CertificatePfxPath = $pfxPath
        SummaryPath = $summaryPath
        ConnectMgGraphCommand = $connectionCommand
    }
    $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $summaryPath -Encoding utf8 -Confirm:$false -ErrorAction Stop
    Write-Host "Application configuration, certificate registration, API consent and requested roles verified."
    Write-Host "Service connections were not tested. Reconnect ZtAssessment in a separate process after permission propagation."
    Write-Host "Connection summary: $summaryPath"
    Write-Host ""
    Write-Host "=== CONNECT TO THE APPLICATION (CERTIFICATE / APP-ONLY) ===" -ForegroundColor Cyan
    Write-Host "Tenant ID              : $($context.TenantId)"
    Write-Host "Client ID              : $($app.AppId)"
    Write-Host "Certificate thumbprint : $($certificate.Thumbprint)"
    Write-Host ""
    Write-Host "Run these commands using the user where the certificate is installed:"
    Write-Host "Disconnect-MgGraph"
    Write-Host $connectionCommand
    Write-Host "Get-MgContext | Select-Object TenantId, ClientId, AuthType"
    Write-Host ""
    Write-Host "Expected AuthType: AppOnly. No delegated scopes or client secret are needed."
    if ($pfxPath -and $isWindowsPlatform) {
        Write-Host "For another machine or Windows user, first import the PFX into Cert:\CurrentUser\My:"
        Write-Host "Import-PfxCertificate -FilePath '$($pfxPath.Replace("'", "''"))' -CertStoreLocation 'Cert:\CurrentUser\My' -Password (Read-Host 'PFX password' -AsSecureString)"
    }
    elseif ($pfxPath) {
        Write-Host "To use the certificate under another user, securely import the PFX into that user's personal certificate store."
    }
    Write-Host "================================================================"
    Write-Host ""
    $summary
    #endregion
}
catch {
    #region Failure report (no automatic rollback)
    Write-Warning "Provisioning failed in tenant '$($context.TenantId)'. No automatic rollback was performed."
    if ($app) {
        Write-Warning "Inspect application object '$($app.Id)' (client ID '$($app.AppId)') before rerunning. Use -ExistingClientId with -CertificateThumbprint or -NewCertificate to update; create mode creates another app."
    }
    if ($sp) {
        Write-Warning "Inspect service principal '$($sp.Id)'; some API permissions and directory/Azure roles may already be granted."
    }
    if ($certificate) {
        $storeDescription = if ($isMac) { 'the current user''s personal store (macOS keychain)' } else { 'Cert:\CurrentUser\My' }
        Write-Warning "The certificate may remain in $storeDescription`: '$($certificate.Thumbprint)'."
    }
    Write-Warning "Inspect certificate output directory '$CertificateOutputPath' for any CER, PFX or summary files created before the failure."
    throw
    #endregion
}
