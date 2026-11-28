.PHONY: up down destroy status inventory ssh

up:        ## create network, fetch image, start the VMs and write the inventory
	./bootstrap.sh up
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
