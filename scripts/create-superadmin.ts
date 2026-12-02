/**
 * Crea la cuenta de soporte técnico con el rol SUPER_ADMIN ya existente.
 * La contraseña se pide en la terminal y solo se guarda el hash bcrypt.
 * Si la identificación ya existe, no modifica esa cuenta ni a ningún otro usuario.
 */
import { PrismaClient } from '@prisma/client';
import bcrypt from 'bcryptjs';

const IDENTIFICATION = 'superadmins';
const EMAIL = 'superadmins@camacon.local';
const NAME = 'Administración y Soporte Técnico';
const ROLE = 'SUPER_ADMIN';
const BCRYPT_ROUNDS = 10;
const MIN_PASSWORD_LENGTH = 12;
const MAX_PASSWORD_BYTES = 72;

const prisma = new PrismaClient();

function assertInteractiveTerminal(): void {
  if (!process.stdin.isTTY || !process.stdout.isTTY || typeof process.stdin.setRawMode !== 'function') {
    throw new Error(
      'La contraseña solo se acepta en una terminal interactiva. Ejecute el contenedor con docker exec -it.',
    );
  }
}

function readHidden(prompt: string): Promise<string> {
  assertInteractiveTerminal();
  return new Promise((resolve) => {
    const stdin = process.stdin;
    process.stdout.write(prompt);
    stdin.setRawMode(true);
    stdin.resume();
    stdin.setEncoding('utf8');
    let value = '';

    const finish = (result: string) => {
      stdin.setRawMode(false);
      stdin.pause();
      stdin.removeListener('data', onData);
      process.stdout.write('\n');
      resolve(result);
    };

    const onData = (chunk: string) => {
      if (chunk === '\u0003') {
        stdin.setRawMode(false);
        process.stdout.write('\n');
        process.exit(130);
      }
      if (chunk === '\r' || chunk === '\n') {
        finish(value);
        return;
      }
      if (chunk === '\u007f' || chunk === '\b') {
        value = value.slice(0, -1);
        return;
      }
      if (chunk.startsWith('\u001b')) return;
      value += chunk;
    };

    stdin.on('data', onData);
  });
}

function assertPasswordPolicy(password: string): void {
  if (password.length < MIN_PASSWORD_LENGTH) {
    throw new Error(`La contraseña debe tener al menos ${MIN_PASSWORD_LENGTH} caracteres.`);
  }
  if (Buffer.byteLength(password, 'utf8') > MAX_PASSWORD_BYTES) {
    throw new Error('La contraseña supera el límite de bcrypt (72 bytes).');
  }
  if (!/[a-zA-Z]/.test(password) || !/[0-9]/.test(password)) {
    throw new Error('La contraseña debe incluir letras y números.');
  }
}

async function askPassword(): Promise<string> {
  const first = await readHidden('Contraseña de la cuenta de soporte: ');
  const second = await readHidden('Confirme la contraseña: ');
  if (first !== second) {
    throw new Error('Las contraseñas no coinciden. No se creó la cuenta.');
  }
  assertPasswordPolicy(first);
  return first;
}

async function main(): Promise<void> {
  const role = await prisma.roleLabel.findUnique({
    where: { role: ROLE },
    select: { role: true, label: true },
  });
  if (!role) {
    throw new Error('El rol SUPER_ADMIN no está en el catálogo. No se creó la cuenta ni se modificó el catálogo.');
  }

  const existing = await prisma.user.findFirst({
    where: {
      OR: [{ identification: IDENTIFICATION }, { email: EMAIL }],
    },
    select: {
      id: true,
      identification: true,
      email: true,
      name: true,
      role: true,
      isActive: true,
    },
  });

  if (existing) {
    if (existing.identification === IDENTIFICATION) {
      console.log('La cuenta ya existe. No se modificó la contraseña ni los permisos.');
      console.log(`Identificación: ${existing.identification}`);
      console.log(`Nombre: ${existing.name}`);
      console.log(`Rol: ${existing.role}`);
      console.log(`Activa: ${existing.isActive ? 'sí' : 'no'}`);
      return;
    }
    throw new Error(
      `El correo ${EMAIL} ya pertenece a otra identificación. No se creó ni se modificó ninguna cuenta.`,
    );
  }

  const menuCount = await prisma.roleMenuPermission.count({ where: { role: ROLE } });
  console.log(`El rol ${ROLE} ya tiene ${menuCount} permisos de menú. No se modifican.`);

  const password = await askPassword();
  const passwordHash = await bcrypt.hash(password, BCRYPT_ROUNDS);

  const created = await prisma.$transaction(async (tx) => {
    const user = await tx.user.create({
      data: {
        identification: IDENTIFICATION,
        email: EMAIL,
        name: NAME,
        password: passwordHash,
        role: ROLE,
        isActive: true,
        mustChangePassword: false,
      },
      select: { id: true, identification: true, name: true, role: true },
    });

    await tx.bitacoraAuditoria.create({
      data: {
        accion: 'CREAR',
        tabla: 'User',
        registroId: user.id,
        valorNuevo: {
          identification: user.identification,
          email: EMAIL,
          name: user.name,
          role: user.role,
          isActive: true,
        },
        usuarioId: user.id,
        usuario: user.name,
        rolUsuario: user.role,
      },
    });

    return user;
  });

  console.log('Cuenta de soporte creada.');
  console.log(`Identificación de acceso: ${created.identification}`);
  console.log(`Nombre: ${created.name}`);
  console.log(`Rol: ${created.role} (${role.label})`);
  console.log('La contraseña quedó almacenada solo como hash. No se modificaron otros usuarios.');
}

main()
  .catch((error: unknown) => {
    const message = error instanceof Error ? error.message : 'No se pudo crear la cuenta de soporte.';
    console.error(message);
    process.exitCode = 1;
  })
  .finally(async () => {
    await prisma.$disconnect();
  });
