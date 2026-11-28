.PHONY: up egress down destroy status inventory ssh

# A VM de saída é configurada com o Ansible do projeto (mesma versão travada em ansible/uv.lock).
EGRESS_PLAYBOOK = cd ../ansible && ANSIBLE_ROLES_PATH=../bootstrap/egress/roles \
	uv run ansible-playbook -i ../bootstrap/inventory.ini ../bootstrap/egress/egress.yml

up:        ## create network, fetch image, start the VMs, write the inventory and set up the egress VM
	./bootstrap.sh up
	$(MAKE) egress
egress:    ## egress VM of the simulated restricted network (squid allowlist + Harbor mirror)
	$(EGRESS_PLAYBOOK)
down:      ## shut down the VMs (keeps disks)
	./bootstrap.sh down
destroy:   ## remove the lab VMs, disks and network
	./bootstrap.sh destroy
status:
	./bootstrap.sh status
inventory:
	./bootstrap.sh inventory
ssh:       ## make ssh VM=desafio-cp1
	./bootstrap.sh ssh $(VM)
