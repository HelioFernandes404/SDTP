# Rede da desafio-egress (2 placas). Só a WAN dá rota padrão e DNS; a placa do lab
# não instala rota (a desafio-net isolada não tem gateway, mas fica explícito).
version: 2
ethernets:
  lan:
    match:
      macaddress: "__LAN_MAC__"
    set-name: lan0
    dhcp4: true
    dhcp4-overrides:
      use-routes: false
      use-dns: false
  wan:
    match:
      macaddress: "__WAN_MAC__"
    set-name: wan0
    dhcp4: true
