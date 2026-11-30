import { authResponse } from '@/server/auth/http';
import { checkSession } from '@/server/auth/session';

export const GET = () =>
  authResponse(async () => {
    const session = await checkSession();
    return {
      user: session
        ? {
            id: session.userId,
            email: session.email,
            name: session.name,
            image: session.image,
            hasPasskey: session.hasPasskey,
          }
        : null,
    };
  });
