targetScope = 'resourceGroup'

@description('Azure region for the App Service and monitoring resources.')
param location string = 'westus2'

@description('Azure region for Azure OpenAI. GPT-6-luna is available in the default region, westus3.')
param aiLocation string = 'westus3'


@secure()
@description('API key required by Hindsight clients.')
param hindsightApiKey string

@secure()
@description('Stencil Cloud API key used by the Jev decision model.')
param stencilCloudApiKey string

@secure()
@description('TypeSafe API key the decision proxy uses when Stencil Cloud fails.')
param typesafeApiKey string

@description('Decision proxy image, built from decision-proxy/ and tagged with its git tree hash.')
param decisionProxyImage string

@secure()
@description('Bearer token accepted by the private OTLP collector endpoint.')
param otelReceiverToken string
@description('Email address that receives Azure Monitor 429 alerts.')
param rateLimitAlertEmail string = 'pedro@vezza.com.br'


@description('Azure OpenAI account name.')
param llmAccountName string = 'cog-hindsight-wu2'

@description('Restore the soft-deleted Azure OpenAI account during recovery.')
param restoreLlmAccount bool = false

@description('Azure OpenAI deployment name for GPT-6-luna.')
param llmDeploymentName string = 'gpt-6-luna'
@description('GlobalStandard quota units allocated to the GPT-6-luna deployment. Each unit provides 1,000 TPM and 1 RPM; 1,000 units provide 1,000,000 TPM and 1,000 RPM.')
param llmDeploymentCapacity int = 1000


@description('Azure OpenAI deployment name for text-embedding-3-small.')
param embeddingDeploymentName string = 'embedding-3-small'
@description('GlobalStandard quota units allocated to text-embedding-3-small. Each unit provides 1,000 TPM and 1 request every 10 seconds.')
param embeddingDeploymentCapacity int = 30

@description('App Service plan name.')
param planName string = 'plan-hindsight-wu2'

@description('Hindsight API App Service name.')
param appName string = 'app-hindsight-wu2'
@description('Public custom hostname for the Hindsight API.')
param apiHostname string = 'hindsight.vza.net'

@description('PostgreSQL Flexible Server name.')
param postgresServerName string = 'pg-hindsight-wu2'

@description('PostgreSQL database name used by Hindsight.')
param postgresDatabaseName string = 'hindsight'

@description('PostgreSQL Flexible Server administrator login.')
param postgresAdminLogin string = 'hindsightadmin'

@secure()
@description('PostgreSQL Flexible Server administrator password.')
param postgresAdminPassword string

@description('OTLP collector App Service name.')
param collectorAppName string = 'otel-hindsight-wu2'

@description('Log Analytics workspace name.')
param logAnalyticsName string = 'law-hindsight-wu2'

@description('Azure Monitor workspace name.')
param monitorWorkspaceName string = 'amw-hindsight-wu2'

@description('Application Insights resource name.')
param applicationInsightsName string = 'ai-hindsight-wu2'

@description('Data Collection Endpoint name.')
param dataCollectionEndpointName string = 'dce-hindsight-wu2'

@description('Data Collection Rule name.')
param dataCollectionRuleName string = 'dcr-hindsight-wu2'
@description('User-assigned identity used by GitHub Actions for Azure deployments.')
param deploymentIdentityName string = 'id-hindsight-deploy-wu2'

@description('User-assigned identity used only by the OTLP collector.')
param otelIdentityName string = 'id-hindsight-otel-wu2'

@description('GitHub organization or user that owns the repository.')
param githubOwner string = 'pedropaulovc'

@description('GitHub repository name.')
param githubRepository string = 'hindsight'

@description('Immutable GitHub owner ID used by the repository subject claim.')
param githubOwnerId string = '577970'

@description('Immutable GitHub repository ID used by the repository subject claim.')
param githubRepositoryId string = '1353841016'

@description('GitHub environment name used by the deployment workflow.')
param githubEnvironment string = 'prod'



// Dependabot tracks the literal stock image on the Dockerfile's first line.
var hindsightImage = trim(replace(first(split(loadTextContent('Dockerfile'), '\n')), 'FROM ', ''))
// Sidecar-enabled apps ignore WEBSITES_PORT and take external traffic on 80 or 8080 only.
var hindsightPort = '8080'
var collectorImage = 'otel/opentelemetry-collector-contrib:0.132.0'
var llmModelName = 'gpt-6-luna'
var llmModelVersion = '2026-09-22'
var embeddingModelName = 'text-embedding-3-small'
var embeddingModelVersion = '1'
var llmBaseUrl = 'https://${llmAccountName}.openai.azure.com/openai/v1'
var embeddingBaseUrl = 'https://${llmAccountName}.openai.azure.com/openai/deployments/${embeddingDeploymentName}?api-version=2024-10-21'
// Sidecar on the app's own loopback; see decision-proxy/default.conf.template.
var decisionProxyPort = '8889'
var collectorBaseUrl = 'https://${collectorAppName}.azurewebsites.net'
var virtualNetworkName = 'vnet-hindsight-wu2'
var appServiceSubnetName = 'snet-appservice'
var postgresSubnetName = 'snet-postgres'
var postgresPrivateDnsZoneName = 'private.postgres.database.azure.com'
var postgresServerFqdn = '${postgresServerName}.postgres.database.azure.com'
var postgresConnectionString = 'postgresql://${postgresAdminLogin}:${uriComponent(postgresAdminPassword)}@${postgresServerFqdn}:5432/${postgresDatabaseName}?sslmode=require'
// Azure's OTLP ingestion routes logs and traces to the DCR streams below.
var logsStreamName = 'Microsoft-OTLP-Logs'
var tracesStreamName = 'Microsoft-OTLP-Traces'



resource deploymentIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: deploymentIdentityName
  location: location
  tags: {
    application: 'hindsight'
    purpose: 'github-actions-deployment'
  }
}

resource otelIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: otelIdentityName
  location: location
  tags: {
    application: 'hindsight'
    purpose: 'otel-collector'
  }
}

resource githubFederatedCredential 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  name: 'github-prod-environment'
  parent: deploymentIdentity
  properties: {
    audiences: [
      'api://AzureADTokenExchange'
    ]
    issuer: 'https://token.actions.githubusercontent.com'
    subject: 'repo:${githubOwner}@${githubOwnerId}/${githubRepository}@${githubRepositoryId}:environment:${githubEnvironment}'
  }
}

var contributorRoleDefinitionId = 'b24988ac-6180-42a0-ab88-20f7382dd24c'
var monitoringMetricsPublisherRoleDefinitionId = '3913510d-42f4-4e42-8a64-420c390055eb'

resource contributorRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, deploymentIdentityName, contributorRoleDefinitionId)
  properties: {
    principalId: deploymentIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', contributorRoleDefinitionId)
  }
}
var roleBasedAccessControlAdministratorRoleDefinitionId = 'f58310d9-a9f6-439a-9e8d-f62e7b41a168'

resource deploymentRoleAdministratorAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, deploymentIdentityName, roleBasedAccessControlAdministratorRoleDefinitionId)
  properties: {
    principalId: deploymentIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleBasedAccessControlAdministratorRoleDefinitionId)
  }
}
var managedIdentityOperatorRoleDefinitionId = 'f1a07417-d97a-45cb-824c-7a7467783830'

resource deploymentIdentityOperatorAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(otelIdentity.id, deploymentIdentityName, managedIdentityOperatorRoleDefinitionId)
  scope: otelIdentity
  properties: {
    principalId: deploymentIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', managedIdentityOperatorRoleDefinitionId)
  }
}
resource virtualNetwork 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: virtualNetworkName
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.20.0.0/16'
      ]
    }
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
  }
}

resource appServiceSubnet 'Microsoft.Network/virtualNetworks/subnets@2024-05-01' = {
  parent: virtualNetwork
  name: appServiceSubnetName
  properties: {
    addressPrefix: '10.20.0.0/26'
    delegations: [
      {
        name: 'appService'
        properties: {
          serviceName: 'Microsoft.Web/serverFarms'
        }
      }
    ]
  }
}

resource postgresSubnet 'Microsoft.Network/virtualNetworks/subnets@2024-05-01' = {
  parent: virtualNetwork
  name: postgresSubnetName
  properties: {
    addressPrefix: '10.20.1.0/28'
    delegations: [
      {
        name: 'postgres'
        properties: {
          serviceName: 'Microsoft.DBforPostgreSQL/flexibleServers'
        }
      }
    ]
  }
}

resource postgresPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: postgresPrivateDnsZoneName
  location: 'global'
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
  }
}

resource postgresPrivateDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: postgresPrivateDnsZone
  name: virtualNetworkName
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: virtualNetwork.id
    }
  }
}



resource plan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: planName
  location: location
  kind: 'linux'
  sku: {
    name: 'B1'
    tier: 'Basic'
    size: 'B1'
    family: 'B'
    capacity: 1
  }
  properties: {
    reserved: true
    perSiteScaling: false
    zoneRedundant: false
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
  }
}

resource postgresServer 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: postgresServerName
  location: location
  sku: {
    name: 'Standard_B1ms'
    tier: 'Burstable'
  }
  dependsOn: [
    postgresPrivateDnsLink
  ]
  properties: {
    administratorLogin: postgresAdminLogin
    administratorLoginPassword: postgresAdminPassword
    backup: {
      backupRetentionDays: 7
      geoRedundantBackup: 'Disabled'
    }
    highAvailability: {
      mode: 'Disabled'
    }
    network: {
      delegatedSubnetResourceId: postgresSubnet.id
      privateDnsZoneArmResourceId: postgresPrivateDnsZone.id
      publicNetworkAccess: 'Disabled'
    }
    storage: {
      autoGrow: 'Disabled'
      storageSizeGB: 32
      type: 'Premium_LRS'
    }
    version: '16'
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'database'
  }
}

resource postgresExtensions 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: postgresServer
  name: 'azure.extensions'
  properties: {
    source: 'user-override'
    value: 'vector,pg_trgm'
  }
}

resource postgresDatabase 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: postgresServer
  name: postgresDatabaseName
  dependsOn: [
    postgresExtensions
  ]
  properties: {
    charset: 'UTF8'
    collation: 'en_US.UTF8'
  }
}

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2025-07-01' = {
  name: logAnalyticsName
  location: location
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    features: {
      disableLocalAuth: false
      enableLogAccessUsingOnlyResourcePermissions: true
    }
    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
    retentionInDays: 30
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
  }
}

resource monitorWorkspace 'Microsoft.Monitor/accounts@2023-04-03' = {
  name: monitorWorkspaceName
  location: location
  properties: {
    publicNetworkAccess: 'Enabled'
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
  }
}

resource applicationInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: applicationInsightsName
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    IngestionMode: 'LogAnalytics'
    WorkspaceResourceId: logAnalytics.id
    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    otelCollection: 'enabled'
  }
}

resource dataCollectionEndpoint 'Microsoft.Insights/dataCollectionEndpoints@2024-03-11' = {
  name: dataCollectionEndpointName
  location: location
  properties: {
    description: 'Data Collection Endpoint for Hindsight OpenTelemetry telemetry.'
    networkAcls: {
      publicNetworkAccess: 'Enabled'
    }
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    otelCollection: 'enabled'
  }
}

resource dataCollectionRule 'Microsoft.Insights/dataCollectionRules@2024-03-11' = {
  name: dataCollectionRuleName
  location: location
  properties: {
    description: 'Direct OTLP telemetry ingestion for Hindsight through an OpenTelemetry Collector.'
    dataCollectionEndpointId: dataCollectionEndpoint.id
    references: {
      applicationInsights: [
        {
          resourceId: applicationInsights.id
          name: 'applicationInsightsResource'
        }
      ]
    }
    dataSources: {
      otelMetrics: [
        {
          streams: [
            'Custom-Metrics-Otel'
          ]
          enrichWithResourceAttributes: [
            '*'
          ]
          enrichWithReference: 'applicationInsightsResource'
          name: 'otelMetricsDataSource'
        }
      ]
      otelLogs: [
        {
          streams: [
            'Microsoft-OTel-Logs'
          ]
          enrichWithResourceAttributes: [
            '*'
          ]
          enrichWithReference: 'applicationInsightsResource'
          replaceResourceIdWithReference: true
          name: 'otelLogsDataSource'
        }
      ]
      otelTraces: [
        {
          streams: [
            'Microsoft-OTel-Traces-Spans'
            'Microsoft-OTel-Traces-Events'
            'Microsoft-OTel-Traces-Resources'
          ]
          enrichWithResourceAttributes: [
            '*'
          ]
          enrichWithReference: 'applicationInsightsResource'
          replaceResourceIdWithReference: true
          name: 'otelTracesDataSource'
        }
      ]
    }
    directDataSources: {
      otelMetrics: [
        {
          streams: [
            'Custom-Metrics-Otel'
          ]
          enrichWithResourceAttributes: [
            '*'
          ]
          enrichWithReference: 'applicationInsightsResource'
          name: 'otelMetricsDataSourceDirect'
        }
      ]
      otelLogs: [
        {
          streams: [
            'Microsoft-OTel-Logs'
          ]
          enrichWithResourceAttributes: [
            '*'
          ]
          enrichWithReference: 'applicationInsightsResource'
          replaceResourceIdWithReference: true
          name: 'otelLogsDataSourceDirect'
        }
      ]
      otelTraces: [
        {
          streams: [
            'Microsoft-OTel-Traces-Spans'
            'Microsoft-OTel-Traces-Events'
            'Microsoft-OTel-Traces-Resources'
          ]
          enrichWithResourceAttributes: [
            '*'
          ]
          enrichWithReference: 'applicationInsightsResource'
          replaceResourceIdWithReference: true
          name: 'otelTracesDataSourceDirect'
        }
      ]
    }
    destinations: {
      monitoringAccounts: [
        {
          accountResourceId: monitorWorkspace.id
          name: 'monitorWorkspace'
        }
      ]
      logAnalytics: [
        {
          workspaceResourceId: logAnalytics.id
          name: 'logAnalytics'
        }
      ]
    }
    dataFlows: [
      {
        streams: [
          'Custom-Metrics-Otel'
        ]
        destinations: [
          'monitorWorkspace'
        ]
      }
      {
        streams: [
          'Microsoft-OTel-Logs'
          'Microsoft-OTel-Traces-Spans'
          'Microsoft-OTel-Traces-Events'
          'Microsoft-OTel-Traces-Resources'
        ]
        destinations: [
          'logAnalytics'
        ]
      }
    ]
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    otelCollection: 'enabled'
  }
}
resource collectorMetricsPublisherAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(dataCollectionRule.id, otelIdentity.id, monitoringMetricsPublisherRoleDefinitionId)
  scope: dataCollectionRule
  properties: {
    principalId: otelIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', monitoringMetricsPublisherRoleDefinitionId)
  }
}

resource llmAccount 'Microsoft.CognitiveServices/accounts@2024-10-01' = {
  name: llmAccountName
  location: aiLocation
  kind: 'OpenAI'
  sku: {
    name: 'S0'
  }
  properties: {
    customSubDomainName: llmAccountName
    disableLocalAuth: false
    publicNetworkAccess: 'Enabled'
    restore: restoreLlmAccount
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'llm-and-embeddings'
  }
}

resource llmDeployment 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: llmAccount
  name: llmDeploymentName
  dependsOn: [
    embeddingDeployment
  ]
  sku: {
    name: 'GlobalStandard'
    capacity: llmDeploymentCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: llmModelName
      version: llmModelVersion
    }
    versionUpgradeOption: 'NoAutoUpgrade'
  }
}

resource embeddingDeployment 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: llmAccount
  name: embeddingDeploymentName
  sku: {
    name: 'GlobalStandard'
    capacity: embeddingDeploymentCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: embeddingModelName
      version: embeddingModelVersion
    }
    versionUpgradeOption: 'NoAutoUpgrade'
  }
}

var llmApiKey = llmAccount.listKeys('2024-10-01').key1
var applicationInsightsConnectionString = applicationInsights.properties.ConnectionString
var dataCollectionEndpointUrl = dataCollectionEndpoint.properties.logsIngestion.endpoint
var dataCollectionRuleImmutableId = dataCollectionRule.properties.immutableId
var azureMonitorTracesEndpoint = '${dataCollectionEndpointUrl}/datacollectionRules/${dataCollectionRuleImmutableId}/streams/${tracesStreamName}/otlp/v1/traces'
var azureMonitorLogsEndpoint = '${dataCollectionEndpointUrl}/datacollectionRules/${dataCollectionRuleImmutableId}/streams/${logsStreamName}/otlp/v1/logs'

var collectorConfig = $$'''
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
        auth:
          authenticator: bearertokenauth/server

processors:
  batch:

extensions:
  azureauth:
    use_default: true
    scopes:
      - https://monitor.azure.com/.default
  bearertokenauth/server:
    token: ${env:OTEL_RECEIVER_TOKEN}

exporters:
  otlphttp/azuremonitor:
    traces_endpoint: $${azureMonitorTracesEndpoint}
    logs_endpoint: $${azureMonitorLogsEndpoint}
    auth:
      authenticator: azureauth

service:
  extensions:
    - azureauth
    - bearertokenauth/server
  pipelines:
    traces:
      receivers:
        - otlp
      processors:
        - batch
      exporters:
        - otlphttp/azuremonitor
    logs:
      receivers:
        - otlp
      processors:
        - batch
      exporters:
        - otlphttp/azuremonitor
'''

resource collectorApp 'Microsoft.Web/sites@2023-12-01' = {
  name: collectorAppName
  location: location
  kind: 'app,linux,container'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${otelIdentity.id}': {}
    }
  }
  dependsOn: [
    deploymentIdentityOperatorAssignment
  ]
  properties: {
    httpsOnly: true
    publicNetworkAccess: 'Enabled'
    clientAffinityEnabled: false
    clientCertEnabled: false
    enabled: true
    serverFarmId: plan.id
    siteConfig: {
      alwaysOn: true
      appCommandLine: '--config=env:OTEL_CONFIG'
      appSettings: [
        {
          name: 'WEBSITES_ENABLE_APP_SERVICE_STORAGE'
          value: 'false'
        }
        {
          name: 'WEBSITES_PORT'
          value: '4318'
        }
        {
          name: 'OTEL_CONFIG'
          value: collectorConfig
        }
        {
          name: 'OTEL_RECEIVER_TOKEN'
          value: otelReceiverToken
        }
        {
          name: 'AZURE_CLIENT_ID'
          value: otelIdentity.properties.clientId
        }
        {
          name: 'WEBSITES_CONTAINER_START_TIME_LIMIT'
          value: '1800'
        }
        {
          name: 'DOCKER_REGISTRY_SERVER_URL'
          value: 'https://index.docker.io'
        }
      ]
      ftpsState: 'Disabled'
      http20Enabled: true
      linuxFxVersion: 'DOCKER|${collectorImage}'
      minTlsVersion: '1.2'
    }
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'otel-collector'
  }
}

resource hindsightApp 'Microsoft.Web/sites@2023-12-01' = {
  name: appName
  location: location
  kind: 'app,linux,container'
  identity: {
    type: 'None'
  }
  dependsOn: [
    postgresDatabase
  ]
  properties: {
    httpsOnly: true
    publicNetworkAccess: 'Enabled'
    clientAffinityEnabled: false
    clientCertEnabled: false
    enabled: true
    serverFarmId: plan.id
    virtualNetworkSubnetId: appServiceSubnet.id
    siteConfig: {
      alwaysOn: true
      appSettings: [
        // The managed PostgreSQL server owns the database; local App Service
        // storage is disabled because no application data belongs on the container.
        {
          name: 'WEBSITES_ENABLE_APP_SERVICE_STORAGE'
          value: 'false'
        }
        {
          name: 'WEBSITES_CONTAINER_START_TIME_LIMIT'
          value: '1800'
        }
        {
          name: 'HINDSIGHT_API_HOST'
          value: '0.0.0.0'
        }
        {
          name: 'HINDSIGHT_API_PORT'
          value: hindsightPort
        }
        {
          name: 'HINDSIGHT_API_LOG_FORMAT'
          value: 'json'
        }
        {
          name: 'HINDSIGHT_API_DATABASE_URL'
          value: postgresConnectionString
        }
        {
          name: 'HINDSIGHT_API_DB_POOL_MIN_SIZE'
          value: '1'
        }
        {
          name: 'HINDSIGHT_API_DB_POOL_MAX_SIZE'
          value: '5'
        }
        {
          name: 'HINDSIGHT_API_LLM_PROVIDER'
          value: 'openai-responses'
        }
        {
          name: 'HINDSIGHT_API_LLM_API_KEY'
          value: llmApiKey
        }
        {
          name: 'HINDSIGHT_API_LLM_MODEL'
          value: llmDeploymentName
        }
        {
          name: 'HINDSIGHT_API_LLM_BASE_URL'
          value: llmBaseUrl
        }
        {
          name: 'HINDSIGHT_API_LLM_REASONING_EFFORT'
          value: 'medium'
        }
        {
          name: 'HINDSIGHT_API_LLM_TEMPERATURE'
          value: 'none'
        }
        {
          name: 'HINDSIGHT_API_WORKER_ID'
          value: 'hindsight-local'
        }
        {
          name: 'HINDSIGHT_API_AUDIT_LOG_ENABLED'
          value: 'true'
        }
        {
          name: 'HINDSIGHT_API_AUDIT_LOG_RETENTION_DAYS'
          value: '14'
        }
        {
          name: 'HINDSIGHT_API_OPERATION_RETENTION_DAYS'
          value: '14'
        }
        {
          name: 'HINDSIGHT_API_MENTAL_MODEL_HISTORY_MAX_ENTRIES'
          value: '5'
        }
        {
          name: 'HINDSIGHT_API_VECTOR_INDEX_MIN_ROWS'
          value: '5000'
        }
        {
          name: 'HINDSIGHT_API_ANN_MAX_SCAN_TUPLES'
          value: '1500'
        }
        {
          name: 'HINDSIGHT_API_CONSOLIDATION_LLM_TIMEOUT'
          value: '1200'
        }
        {
          name: 'HINDSIGHT_API_REFLECT_LLM_TIMEOUT'
          value: '1200'
        }
        {
          name: 'HINDSIGHT_API_REFLECT_WALL_TIMEOUT'
          value: '1200'
        }
        {
          name: 'HINDSIGHT_API_EMBEDDINGS_PROVIDER'
          value: 'openai'
        }
        {
          name: 'HINDSIGHT_API_EMBEDDINGS_OPENAI_API_KEY'
          value: llmApiKey
        }
        {
          name: 'HINDSIGHT_API_EMBEDDINGS_OPENAI_MODEL'
          value: embeddingModelName
        }
        {
          // Must equal the vector(n) size of memory_units.embedding and mental_models.embedding:
          // Hindsight refuses to start on a mismatch once those tables hold rows.
          name: 'HINDSIGHT_API_EMBEDDINGS_OPENAI_DIMENSIONS'
          value: '512'
        }
        {
          name: 'HINDSIGHT_API_EMBEDDINGS_OPENAI_BASE_URL'
          value: embeddingBaseUrl
        }
        {
          name: 'HINDSIGHT_API_DECISION_MODEL_PROVIDER'
          value: 'typesafe'
        }
        {
          name: 'HINDSIGHT_API_DECISION_MODEL_BASE_URL'
          value: 'http://127.0.0.1:${decisionProxyPort}'
        }
        {
          name: 'HINDSIGHT_API_DECISION_MODEL_API_KEY'
          value: stencilCloudApiKey
        }
        {
          name: 'DECISION_PROXY_TYPESAFE_API_KEY'
          value: typesafeApiKey
        }
        {
          name: 'HINDSIGHT_API_DECISION_MODEL_MODEL'
          value: 'jev-latest'
        }
        {
          name: 'HINDSIGHT_API_RECALL_DECISION_MODEL_PRUNE'
          value: 'false'
        }
        {
          name: 'HINDSIGHT_API_TENANT_EXTENSION'
          value: 'hindsight_api.extensions.builtin.tenant:ApiKeyTenantExtension'
        }
        {
          name: 'HINDSIGHT_API_TENANT_API_KEY'
          value: hindsightApiKey
        }
        {
          name: 'HINDSIGHT_API_OTEL_TRACES_ENABLED'
          value: 'true'
        }
        {
          name: 'HINDSIGHT_API_OTEL_EXPORTER_OTLP_ENDPOINT'
          value: collectorBaseUrl
        }
        {
          name: 'HINDSIGHT_API_OTEL_EXPORTER_OTLP_HEADERS'
          value: 'Authorization=Bearer ${otelReceiverToken}'
        }
        {
          name: 'HINDSIGHT_API_OTEL_SERVICE_NAME'
          value: 'hindsight-api'
        }
        {
          name: 'HINDSIGHT_API_OTEL_DEPLOYMENT_ENVIRONMENT'
          value: 'production'
        }
        {
          name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
          value: applicationInsightsConnectionString
        }
        {
          name: 'OTEL_SERVICE_NAME'
          value: 'hindsight-api'
        }
        {
          name: 'OTEL_RESOURCE_ATTRIBUTES'
          value: 'cloud.provider=azure,cloud.region=${location},service.namespace=hindsight'
        }
      ]
      ftpsState: 'Disabled'
      http20Enabled: true
      // The containers are the sitecontainers resources below.
      linuxFxVersion: 'sitecontainers'
      minTlsVersion: '1.2'
    }
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'api'
  }
}

resource decisionProxyContainer 'Microsoft.Web/sites/sitecontainers@2025-03-01' = {
  parent: hindsightApp
  name: 'decision-proxy'
  dependsOn: [
    hindsightContainer
  ]
  properties: {
    image: decisionProxyImage
    isMain: false
    targetPort: decisionProxyPort
    authType: 'Anonymous'
    // The proxy gets its one key and none of the app's other secrets.
    inheritAppSettingsAndConnectionStrings: false
    environmentVariables: [
      {
        name: 'TYPESAFE_API_KEY'
        // The name of the app setting that holds the value.
        value: 'DECISION_PROXY_TYPESAFE_API_KEY'
      }
    ]
  }
}

resource hindsightContainer 'Microsoft.Web/sites/sitecontainers@2025-03-01' = {
  parent: hindsightApp
  name: 'main'
  properties: {
    image: hindsightImage
    isMain: true
    targetPort: hindsightPort
    authType: 'Anonymous'
    inheritAppSettingsAndConnectionStrings: true
  }
}

resource hindsightAppDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'hindsight-app-to-log-analytics'
  scope: hindsightApp
  properties: {
    logAnalyticsDestinationType: 'Dedicated'
    workspaceId: logAnalytics.id
    logs: [
      {
        category: 'AppServiceConsoleLogs'
        enabled: true
      }
      {
        category: 'AppServiceAppLogs'
        enabled: true
      }
      {
        category: 'AppServiceHTTPLogs'
        enabled: true
      }
      {
        category: 'AppServicePlatformLogs'
        enabled: true
      }
    ]
  }
}

resource collectorAppDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'otel-collector-to-log-analytics'
  scope: collectorApp
  properties: {
    logAnalyticsDestinationType: 'Dedicated'
    workspaceId: logAnalytics.id
    logs: [
      {
        category: 'AppServiceConsoleLogs'
        enabled: true
      }
      {
        category: 'AppServiceAppLogs'
        enabled: true
      }
      {
        category: 'AppServicePlatformLogs'
        enabled: true
      }
    ]
  }
}
// Errors in Hindsight's own log, with Database marking the ones that come from Postgres.
// The traceback of a failed query names the function that ran it, and names such as
// `_process_one_llm_batch` made the Postgres overload of December 14 and 15, 2026 look
// like model errors, so the two alerts below split on Database.
var hindsightErrorLogs = format('''
AppServiceConsoleLogs
| where _ResourceId =~ '{0}'
| where ResultDescription has_any ('ERROR', 'CRITICAL')
| extend payload = parse_json(ResultDescription)
| extend
    Severity = tostring(payload.severity),
    Error = tostring(payload.message),
    Logger = tostring(payload.logger),
    Exception = tostring(payload.exception)
| where Severity in~ ('ERROR', 'CRITICAL')
| extend ErrorText = strcat(Error, '\n', Exception)
| extend Database = Logger == 'hindsight_api.engine.db_utils'
    or Logger startswith 'hindsight_api.engine.db_utils.'
    or ErrorText has_any ('asyncpg', 'PostgresError', 'QueryCanceledError', 'TooManyConnectionsError', 'DeadlockDetectedError', 'deadlock detected', 'out of shared memory', 'statement timeout', 'lock timeout', 'too many clients', 'connection slots', 'connection was closed in the middle', 'could not serialize access')
''', hindsightApp.id)

var hindsightModelErrorFilter = '''
| where not(Database)
| where Error has_any ('embedding', 'openai', 'typesafe', 'stencil', 'systemone', 'jev', 'decision_model', 'rerank', 'reranker', 'llm', 'model')
    or Exception has_any ('embedding', 'openai', 'typesafe', 'stencil', 'systemone', 'jev', 'decision_model', 'rerank', 'reranker', 'llm', 'model')
    or Logger has_any ('decision_model', 'decision_reranker')
| where (Error !has '429' and (isempty(Exception) or Exception !has '429'))
    or Error has_any ('typesafe', 'stencil', 'systemone', 'jev', 'decision_model')
    or Exception has_any ('typesafe', 'stencil', 'systemone', 'jev', 'decision_model')
    or Logger has_any ('decision_model', 'decision_reranker')
| where not (
    (Error contains 'Failed to generate batch embeddings' or Exception contains 'Failed to generate batch embeddings')
    and (Error contains 'maximum input length is 8192 tokens' or Exception contains 'maximum input length is 8192 tokens')
)
'''

resource hindsightAppModelErrorAlert 'Microsoft.Insights/scheduledQueryRules@2021-08-01' = {
  name: 'alert-hindsight-app-model-errors'
  location: location
  kind: 'LogAlert'
  properties: {
    displayName: 'Hindsight application model errors'
    description: 'Alerts when, within 15 minutes, the Hindsight API logs more than three errors that are an Azure OpenAI LLM or embedding error, or a Jev decision model error (including HTTP 429) that neither Stencil Cloud nor TypeSafe could answer, excluding Azure OpenAI HTTP 429 and the known oversized embedding input validation error. Postgres errors have their own alert.'
    severity: 2
    enabled: true
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    autoMitigate: true
    scopes: [
      logAnalytics.id
    ]
    criteria: {
      allOf: [
        {
          query: '${hindsightErrorLogs}${hindsightModelErrorFilter}'
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 3
          resourceIdColumn: '_ResourceId'
        }
      ]
    }
    actions: {
      actionGroups: [
        rateLimitActionGroup.id
      ]
    }
    skipQueryValidation: false
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'error-alerting'
  }
}

// Database errors come in bursts for as long as an overload lasts, so they are counted over
// 6 hours: one alert per overload instead of one per burst. Up to 8 in 6 hours is normal.
// The alert also resolves up to 6 hours late, and a second overload in that time sends no
// new email. Failures to reach Postgres are a separate Reason, with their own count and email.
//
// While Postgres is down, the worker retries every second, so a restart of a few seconds
// logs as much as an overload does: Azure's maintenance on January 2, 2027 restarted it
// twice and logged 26 errors. Failures to reach Postgres therefore count only when five
// 5-minute periods have at least two of them, which two restarts of up to 5 minutes each
// can't fill, or when Postgres says that it crashed: it refuses connections with "in
// recovery mode" then, and with "starting up" after a planned restart. Refused logins, a
// server that is out of connections and failed queries always count. The query returns the
// log lines it counted.
var hindsightDatabaseErrorQuery = '''
let DatabaseErrors = materialize(
{0}| where Database
| extend Crashed = ErrorText has_any ('CrashShutdownError', 'crash of another server process', 'in recovery mode')
| extend Unreachable = not(ErrorText has_any ('CrashShutdownError', 'TooManyConnectionsError', 'too many clients', 'connection slots', 'DeadlockDetectedError', 'deadlock detected', 'QueryCanceledError', 'statement timeout', 'lock timeout', 'out of shared memory', 'could not serialize access'))
    and (ErrorText has_any ('CannotConnectNowError', 'the database system is', 'AdminShutdownError', 'terminating connection due to administrator command', 'ConnectionDoesNotExistError', 'connection was closed in the middle', 'connection is closed', 'ConnectionRefusedError', 'Connection refused', 'Connect call failed', 'ConnectionResetError', 'Connection reset by peer', 'ConnectionAbortedError', 'BrokenPipeError')
        or (ErrorText has 'connect_utils' and ErrorText has_any ('TimeoutError', 'OSError', 'gaierror', 'SSLEOFError', 'SSLZeroReturnError')))
| project-away payload, ErrorText
);
let CountUnreachable = toscalar(DatabaseErrors
| summarize Failures = countif(Unreachable), Crashes = countif(Crashed) by Period = bin(TimeGenerated, 5m)
| summarize countif(Failures >= 2) >= 5 or sum(Crashes) > 0);
DatabaseErrors
| where not(Unreachable) or CountUnreachable
| extend Reason = iff(Unreachable, 'Hindsight cannot reach Postgres', 'Queries or logins fail')
'''

resource hindsightDatabaseErrorAlert 'Microsoft.Insights/scheduledQueryRules@2021-08-01' = {
  name: 'alert-hindsight-database-errors'
  location: location
  kind: 'LogAlert'
  properties: {
    displayName: 'Hindsight database errors'
    description: 'Alerts when, within 6 hours, the Hindsight API logs 20 or more Postgres errors such as timeouts, deadlocks or a full lock table, or 20 or more failures to reach Postgres. Those failures count only if at least five 5-minute periods have them or Postgres crashed, so short restarts stay quiet. The Reason dimension says which.'
    severity: 2
    enabled: true
    evaluationFrequency: 'PT15M'
    windowSize: 'PT6H'
    autoMitigate: true
    scopes: [
      logAnalytics.id
    ]
    criteria: {
      allOf: [
        {
          query: format(hindsightDatabaseErrorQuery, hindsightErrorLogs)
          timeAggregation: 'Count'
          dimensions: [
            {
              name: 'Reason'
              operator: 'Include'
              values: [
                '*'
              ]
            }
          ]
          operator: 'GreaterThan'
          threshold: 19
          resourceIdColumn: '_ResourceId'
        }
      ]
    }
    actions: {
      actionGroups: [
        rateLimitActionGroup.id
      ]
    }
    skipQueryValidation: false
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'error-alerting'
  }
}

// Hindsight sees no error while TypeSafe answers, so only the proxy's own log shows
// that Stencil is out and TypeSafe is billed instead. Hitting the per-minute limit is
// normal and spans at most two 5-minute periods, so it takes three periods within the
// hour in which most calls fell back. Steady traffic after the hourly limit is used up
// can do that too. A refused key does not recover by itself and needs only a few calls.
resource decisionFallbackAlert 'Microsoft.Insights/scheduledQueryRules@2021-08-01' = {
  name: 'alert-hindsight-decision-fallback'
  location: location
  kind: 'LogAlert'
  properties: {
    displayName: 'Hindsight decision calls fall back to TypeSafe'
    description: 'Alerts when Stencil Cloud refuses its key or plan (HTTP 401, 402 or 403), or when most Jev decision calls fell back to TypeSafe in at least three 5-minute periods of the last hour. Hindsight keeps working, but TypeSafe is billed. The Reason dimension says which.'
    severity: 2
    enabled: true
    evaluationFrequency: 'PT15M'
    windowSize: 'PT1H'
    autoMitigate: true
    scopes: [
      logAnalytics.id
    ]
    criteria: {
      allOf: [
        {
          query: format('''
AppServiceConsoleLogs
| where _ResourceId =~ '{0}'
| where ResultDescription has 'decision_proxy'
| extend call = parse_json(ResultDescription)
| where tostring(call.logger) == 'decision_proxy'
| extend StencilStatus = toint(extract(@'^(\d+)', 1, tostring(call.upstream_status)))
| extend Refused = StencilStatus in (401, 402, 403)
| extend FellBack = tostring(call.provider) != 'stencil' and not(Refused)
| summarize Calls = count(), Refusals = countif(Refused), Fallbacks = countif(FellBack) by _ResourceId, Period = bin(TimeGenerated, 5m)
| summarize Refusals = sum(Refusals), Fallbacks = sum(Fallbacks), BadPeriods = countif(Fallbacks * 2 > Calls - Refusals) by _ResourceId
| extend Reason = pack_array(
    iff(Refusals > 3, 'Stencil refuses the key or plan', ''),
    iff(Fallbacks >= 10 and BadPeriods >= 3, 'Most calls keep falling back', ''))
| mv-expand Reason to typeof(string)
| where isnotempty(Reason)
''', hindsightApp.id)
          timeAggregation: 'Count'
          dimensions: [
            {
              name: 'Reason'
              operator: 'Include'
              values: [
                '*'
              ]
            }
          ]
          operator: 'GreaterThan'
          threshold: 0
          resourceIdColumn: '_ResourceId'
        }
      ]
    }
    actions: {
      actionGroups: [
        rateLimitActionGroup.id
      ]
    }
    skipQueryValidation: false
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'error-alerting'
  }
}

resource rateLimitActionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: 'ag-hindsight-429'
  location: 'global'
  properties: {
    enabled: true
    groupShortName: 'hindsight429'
    emailReceivers: [
      {
        name: 'Pedro'
        emailAddress: rateLimitAlertEmail
        useCommonAlertSchema: true
      }
    ]
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'rate-limit-alerting'
  }
}

resource llmRateLimitAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-hindsight-llm-429'
  location: 'global'
  properties: {
    description: 'Alerts when an Azure OpenAI model request returns HTTP 429.'
    severity: 2
    enabled: true
    scopes: [
      llmAccount.id
    ]
    evaluationFrequency: 'PT1M'
    windowSize: 'PT5M'
    autoMitigate: true
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'AzureModelRequests429'
          criterionType: 'StaticThresholdCriterion'
          metricName: 'AzureOpenAIRequests'
          metricNamespace: 'Microsoft.CognitiveServices/accounts'
          operator: 'GreaterThan'
          threshold: 3
          timeAggregation: 'Total'
          skipMetricValidation: false
          dimensions: [
            {
              name: 'StatusCode'
              operator: 'Include'
              values: [
                '429'
              ]
            }
          ]
        }
      ]
    }
    actions: [
      {
        actionGroupId: rateLimitActionGroup.id
      }
    ]
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'rate-limit-alerting'
  }
}

// HTTP 408 is left out: it is what Azure records when Hindsight drops a request, mostly
// because Hindsight's own caller hung up. It caused 12 of the 13 alerts in December 2026,
// at the times of the "Cancelled after ...: client disconnected" lines in the app log. No
// alert covers those lines, which are logged as INFO.
resource llmGenericErrorAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-hindsight-llm-errors'
  location: 'global'
  properties: {
    description: 'Alerts when an Azure OpenAI model request returns a non-success status other than HTTP 408 or 429.'
    severity: 2
    enabled: true
    scopes: [
      llmAccount.id
    ]
    evaluationFrequency: 'PT1M'
    windowSize: 'PT5M'
    autoMitigate: true
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'AzureGenericModelErrors'
          criterionType: 'StaticThresholdCriterion'
          metricName: 'AzureOpenAIRequests'
          metricNamespace: 'Microsoft.CognitiveServices/accounts'
          operator: 'GreaterThan'
          threshold: 3
          timeAggregation: 'Total'
          skipMetricValidation: false
          dimensions: [
            {
              name: 'StatusCode'
              operator: 'Exclude'
              values: [
                '200'
                '408'
                '429'
              ]
            }
          ]
        }
      ]
    }
  }
  tags: {
    application: 'hindsight'
    managedBy: 'bicep'
    purpose: 'error-alerting'
  }
}

output apiUrl string = 'https://${apiHostname}'
output apiHostname string = apiHostname
output apiHostnameCnameTarget string = '${appName}.azurewebsites.net'
output apiHostnameVerificationId string = hindsightApp.properties.customDomainVerificationId
output collectorUrl string = collectorBaseUrl
output applicationInsightsId string = applicationInsights.id
output dataCollectionRuleId string = dataCollectionRule.id
output dataCollectionEndpointId string = dataCollectionEndpoint.id
output dataCollectionEndpoint string = dataCollectionEndpointUrl
output dataCollectionRuleImmutableId string = dataCollectionRuleImmutableId
output llmEndpoint string = llmBaseUrl
output embeddingEndpoint string = embeddingBaseUrl
output postgresServerFqdn string = postgresServerFqdn
output hindsightAppDiagnosticsId string = hindsightAppDiagnostics.id
output collectorAppDiagnosticsId string = collectorAppDiagnostics.id
output rateLimitActionGroupId string = rateLimitActionGroup.id
output llmRateLimitAlertId string = llmRateLimitAlert.id
output llmGenericErrorAlertId string = llmGenericErrorAlert.id
output hindsightAppModelErrorAlertId string = hindsightAppModelErrorAlert.id
output decisionFallbackAlertId string = decisionFallbackAlert.id
