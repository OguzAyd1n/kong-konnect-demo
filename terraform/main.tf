terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
  }
}

provider "azurerm" {
  features {}
}

resource "azurerm_resource_group" "demo" {
  name     = "kong-konnect-demo-rg"
  location = "North Europe"
}

resource "azurerm_kubernetes_cluster" "demo" {
  name                = "kong-konnect-demo-aks"
  location            = azurerm_resource_group.demo.location
  resource_group_name = azurerm_resource_group.demo.name
  dns_prefix          = "kongdemo"

  default_node_pool {
    name       = "default"
    node_count = 1
    vm_size    = "Standard_EC2ads_v5"
  }

  identity {
    type = "SystemAssigned"
  }

  tags = {
    project = "kong-konnect-demo"
  }
}