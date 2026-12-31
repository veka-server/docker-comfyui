FROM nvidia/cuda:13.0.2-cudnn-runtime-ubuntu24.04

COPY entrypoint.sh /app/entrypoint.sh

# Configuration pour éviter les interactions durant l'installation des paquets
ENV DEBIAN_FRONTEND=noninteractive

# Python 3.12 (natif Ubuntu 24.04) + toolchain de build pour les paquets qui compilent (triton, etc.)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        git wget build-essential \
        python3.12 python3.12-venv python3.12-dev python3-pip \
        libgl1-mesa-dev libglib2.0-0 libsm6 libxrender1 libxext6 \
        libgoogle-perftools4 libtcmalloc-minimal4 && \
    rm -rf /var/lib/apt/lists/* && \
    mkdir -p /app && \
    if getent passwd 1000 >/dev/null; then \
        OLDUSER=$(getent passwd 1000 | cut -d: -f1); \
        OLDGROUP=$(getent group 1000 | cut -d: -f1); \
        usermod -l comfyui -d /app "$OLDUSER"; \
        groupmod -n comfyui "$OLDGROUP"; \
        usermod -s /bin/bash comfyui; \
    else \
        groupadd -g 1000 comfyui && \
        useradd -m -s /bin/bash -u 1000 -g 1000 --home /app comfyui; \
    fi && \
    ln -sf /app /home/comfyui && \
    chown -R comfyui:comfyui /app && \
    chmod +x /app/entrypoint.sh

# Ubuntu 24.04 a un python "externally managed" (PEP 668) : on isole dans un venv
RUN python3.12 -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"

WORKDIR /app

# install comfyui stock
RUN git clone --depth 1 https://github.com/comfyanonymous/ComfyUI.git comfyui

# PyTorch cu130 - remplace le pip install -r requirements.txt classique pour torch,
# car requirements.txt de ComfyUI ne fixe pas de variante CUDA précise
RUN pip install --upgrade pip && \
    pip install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu130 && \
    pip install -r /app/comfyui/requirements.txt

WORKDIR /app/comfyui/custom_nodes

# Add support for GGUF
RUN git clone https://github.com/molbal/ComfyUI-GGUF ComfyUI-GGUF ;
RUN pip install -r /app/comfyui/custom_nodes/ComfyUI-GGUF/requirements.txt ;

# add support multi GPU
RUN git clone https://github.com/pollockjj/ComfyUI-MultiGPU.git ComfyUI-MultiGPU ;

# Correctif : ComfyUI a retiré lowvram_available de comfy.model_management,
# mais MultiGPU l'importe encore dans distorch_2.py.
# Sans effet si MultiGPU corrige l'import en amont.
RUN sed -i -E 's/^(\s*)(from comfy\.model_management import .*)lowvram_available, (.*)$/\1\2\3\n\1lowvram_available = True/' \
        ComfyUI-MultiGPU/distorch_2.py && \
    python -m py_compile ComfyUI-MultiGPU/distorch_2.py

# Correctif : "guarded_load_list() got an unexpected keyword argument 'modules'"
# Depuis le 15/12/2026, ComfyUI passe un paramètre `modules` à _load_list,
# que la version de remplacement de MultiGPU ne connaît pas.
# On accepte ce paramètre et on le transmet à la fonction d'origine de ComfyUI.
# Le build échoue si le patch ne s'applique pas.
RUN sed -i -E \
        -e 's/^(\s*)def guarded_load_list\(self, for_dynamic=False, default_device=None\):$/\1def guarded_load_list(self, for_dynamic=False, default_device=None, **kwargs):/' \
        -e 's/^(\s*)return original\(self, for_dynamic=for_dynamic, default_device=default_device\)$/\1return original(self, for_dynamic=for_dynamic, default_device=default_device, **kwargs)/' \
        -e 's/^(\s*)if _graph_requires_guard\(self\.model\):$/\1if kwargs.get("modules") is None and _graph_requires_guard(self.model):/' \
        ComfyUI-MultiGPU/clip_dynamic_load_list_guard.py && \
    test "$(grep -c '\*\*kwargs' ComfyUI-MultiGPU/clip_dynamic_load_list_guard.py)" -eq 3 && \
    grep -q 'if kwargs.get("modules") is None and' ComfyUI-MultiGPU/clip_dynamic_load_list_guard.py && \
    python -m py_compile ComfyUI-MultiGPU/clip_dynamic_load_list_guard.py
    
# Correctif : "CUDA error: an illegal memory access" quand un modèle tourne sur un autre GPU
# que le principal (ex. text encoder sur cuda:2) et que le P2P est indisponible (cartes GeForce).
# La protection DLPack de MultiGPU prend le GPU principal (cuda:0) comme GPU d'exécution et y
# recopie les tenseurs, alors que comfy_kitchen lance ses kernels sur le GPU du tenseur (cuda:2) :
# le kernel reçoit des pointeurs vers la mémoire d'un autre GPU -> plantage.
# On utilise le GPU du tenseur comme GPU d'exécution : plus de recopie, tout reste sur le même GPU.
# Le build échoue si le patch ne s'applique pas.
RUN sed -i -E 's/^(\s*)exec_device = get_current_device\(\)$/\1exec_device = tensor_device  # patch dockerfile/' \
        ComfyUI-MultiGPU/__init__.py && \
    grep -q "exec_device = tensor_device  # patch dockerfile" ComfyUI-MultiGPU/__init__.py && \
    python -m py_compile ComfyUI-MultiGPU/__init__.py
    
# Correctif : MultiGPU (p2p_registry.py) charge "libcudart.so" via ctypes, nom SANS version.
# Ni l'image runtime ni les wheels pip ne fournissent ce nom (seulement libcudart.so.13),
# d'où "OSError: libcudart.so: cannot open shared object file".
# On crée le nom manquant vers la copie déjà utilisée par torch (une seule libcudart en mémoire),
# dans un dossier dédié enregistré auprès du linker : marche quel que soit l'utilisateur ou l'env.
# Le build échoue ici si la bibliothèque est introuvable, plutôt qu'au premier rendu.
RUN CUDART="$(find /opt/venv /usr/local/cuda/ -name 'libcudart.so.[0-9]*' -print -quit 2>/dev/null)" && \
    test -n "$CUDART" && \
    mkdir -p /opt/cudart-shim && \
    ln -sf "$CUDART" /opt/cudart-shim/libcudart.so && \
    echo /opt/cudart-shim > /etc/ld.so.conf.d/zz-cudart-shim.conf && \
    ldconfig && \
    python -c "import ctypes; ctypes.CDLL('libcudart.so'); print('libcudart.so OK ->', '$CUDART')"
   
# node for llm api
RUN git clone https://github.com/veka-server/ComfyUI-OpenAI-Compat-LLM-Node;
RUN pip install -r /app/comfyui/custom_nodes/ComfyUI-OpenAI-Compat-LLM-Node/requirements.txt ;

RUN git clone https://github.com/kijai/ComfyUI-KJNodes;
RUN pip install -r /app/comfyui/custom_nodes/ComfyUI-KJNodes/requirements.txt ;

RUN git clone https://github.com/entropicnoise/MiniMax-H3-Combined-Image-And-Reference-to-Video

WORKDIR /app/comfyui

# Copier le dossier workflow dans le conteneur
COPY workflow /app/workflow

# Copier la config comfyui
COPY comfyui/user/default/comfy.settings.json /app/comfyui/user/default/comfy.settings.json

# Ports exposés pour ComfyUI et VNC/NoVNC
EXPOSE 6080 8188

VOLUME /app/comfyui/output
VOLUME /app/comfyui/input
VOLUME /app/comfyui/models/checkpoints
VOLUME /app/comfyui/models/clip
VOLUME /app/comfyui/models/clip_vision
VOLUME /app/comfyui/models/controlnet
VOLUME /app/comfyui/models/diffusers
VOLUME /app/comfyui/models/diffusion_models
VOLUME /app/comfyui/models/embeddings
VOLUME /app/comfyui/models/gligen
VOLUME /app/comfyui/models/hypernetworks
VOLUME /app/comfyui/models/loras
VOLUME /app/comfyui/models/photomaker
VOLUME /app/comfyui/models/style_models
VOLUME /app/comfyui/models/unet
VOLUME /app/comfyui/models/upscale_models
VOLUME /app/comfyui/models/vae
VOLUME /app/comfyui/models/vae_approx

ENTRYPOINT ["/app/entrypoint.sh"]
